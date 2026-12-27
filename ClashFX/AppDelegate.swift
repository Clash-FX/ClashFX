//
//  AppDelegate.swift
//  ClashX
//
//  Created by CYC on 2018/6/10.
//  Copyright © 2018年 yichengchen. All rights reserved.
//

import Alamofire
import Cocoa
import CocoaLumberjack
import CoreFoundation
import Darwin
import KeyboardShortcuts
import LetsMove
import RxCocoa
import RxSwift
import SystemConfiguration
import Yams

let statusItemLengthWithSpeed: CGFloat = 65

enum OutboundModeChangeSource: String {
    case menu
    case globalShortcut = "global-shortcut"
    case configReload = "config-reload"
}

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    private enum EnhancedModeLaunchPreparation {
        case success(port: String, secret: String, dnsPort: Int, proxyPorts: [Int])
        case failure(String)
    }

    private struct EnhancedModePreparedConfig {
        let launchPath: String
        let launchInfo: EnhancedModeLaunchPreparation
    }

    private enum EnhancedModeConfigPreparationResult {
        case prepared(EnhancedModePreparedConfig)
        case failed(String)
    }

    private final class EnhancedModeCoreResumeGate {
        private let lock = NSLock()
        private var didResume = false
        private var result: String?

        func resume(_ operation: () -> String?) -> String? {
            lock.lock()
            defer { lock.unlock() }
            guard !didResume else { return result }
            didResume = true
            result = operation()
            return result
        }
    }

    private enum EnhancedModeStartRequestResult {
        case reply(String?)
        case xpcFailure
        case timedOut
    }

    private enum EnhancedModeOwnershipStatusResult {
        case status(running: Bool, configPath: String?, launchID: String?)
        case unavailable(String)
    }

    private enum EnhancedModeListenerOwnership: Equatable {
        case ready
        case missingProxyPorts([Int])
        case notCurrentLaunch
        case unknown
    }

    private struct EnhancedModeOwnershipBlock: Equatable {
        let requestID: UUID
        let generation: UInt64
        let launchID: UUID
        let configPath: String
        var helperLaunchID: String?
    }

    private struct EnhancedModeLaunchContext {
        let generation: UInt64
        let launchID: UUID
        let apiPort: String
        let secret: String
        let dnsPort: Int
        let dnsHost: String
        let proxyPorts: [Int]
        let configPath: String
        let deadline: Date

        var identity: EnhancedModeLifecycleIdentity {
            EnhancedModeLifecycleIdentity(generation: generation, launchID: launchID)
        }
    }

    private enum WakeCoreHealth {
        case healthy
        case unhealthy(String)
    }

    private enum EnhancedModeDataPlaneHealth {
        case healthy(delay: Int)
        case coreUnavailable(String)
        case networkUnavailable(coreReason: String, directReason: String)
    }

    private struct EnhancedModeDataPlaneProbeContext {
        let urls: [String]
        var index: Int
        var coreFailureReasons: [String]
        var directFailureReasons: [String]
    }

    private struct TunInterfaceState {
        let name: String
        let ipv4: String?
        let isUp: Bool
    }

    private struct OutboundModeChangeRequest {
        let id: Int
        let mode: ClashProxyMode
        let source: OutboundModeChangeSource
        let closeConnections: Bool
        let completion: ((Bool) -> Void)?
    }

    private(set) var statusItem: NSStatusItem!
    @IBOutlet var checkForUpdateMenuItem: NSMenuItem!

    @IBOutlet var statusMenu: NSMenu!
    @IBOutlet var proxySettingMenuItem: NSMenuItem!
    @IBOutlet var autoStartMenuItem: NSMenuItem!

    @IBOutlet var proxyModeGlobalMenuItem: NSMenuItem!
    @IBOutlet var proxyModeDirectMenuItem: NSMenuItem!
    @IBOutlet var proxyModeRuleMenuItem: NSMenuItem!
    @IBOutlet var allowFromLanMenuItem: NSMenuItem!
    @IBOutlet var enhancedModeMenuItem: NSMenuItem!

    @IBOutlet var proxyModeMenuItem: NSMenuItem!
    @IBOutlet var showNetSpeedIndicatorMenuItem: NSMenuItem!
    @IBOutlet var dashboardMenuItem: NSMenuItem!
    @IBOutlet var separatorLineTop: NSMenuItem!
    @IBOutlet var sepatatorLineEndProxySelect: NSMenuItem!
    @IBOutlet var configSeparatorLine: NSMenuItem!
    @IBOutlet var configRemoteResourcesSeparator: NSMenuItem!
    @IBOutlet var logLevelMenuItem: NSMenuItem!
    @IBOutlet var httpPortMenuItem: NSMenuItem!
    @IBOutlet var socksPortMenuItem: NSMenuItem!
    @IBOutlet var apiPortMenuItem: NSMenuItem!
    @IBOutlet var ipMenuItem: NSMenuItem!
    @IBOutlet var remoteConfigAutoupdateMenuItem: NSMenuItem!
    @IBOutlet var copyExportCommandMenuItem: NSMenuItem!
    @IBOutlet var copyExportCommandExternalMenuItem: NSMenuItem!
    @IBOutlet var externalControlSeparator: NSMenuItem!
    @IBOutlet var connectionsMenuItem: NSMenuItem!

    // Items without existing outlets, wired via storyboard
    @IBOutlet var benchmarkMenuItem: NSMenuItem!
    @IBOutlet var configsMenuItem: NSMenuItem!
    @IBOutlet var helpMenuItem: NSMenuItem!
    @IBOutlet var aboutMenuItem: NSMenuItem!
    @IBOutlet var showLogMenuItem: NSMenuItem!
    @IBOutlet var portsMenuItem: NSMenuItem!
    @IBOutlet var openConfigFolderMenuItem: NSMenuItem!
    @IBOutlet var reloadConfigMenuItem: NSMenuItem!
    @IBOutlet var updateExternalResourceMenuItem: NSMenuItem!
    @IBOutlet var remoteConfigMenuItem: NSMenuItem!
    @IBOutlet var remoteControllerMenuItem: NSMenuItem!

    // Section separators
    @IBOutlet var proxyActionsSeparator: NSMenuItem!
    @IBOutlet var generalSettingsSeparator: NSMenuItem!
    @IBOutlet var toolsSeparator: NSMenuItem!

    // Programmatically-added items stored for visibility management
    var langMenuItem: NSMenuItem?
    var configEditorMenuItem: NSMenuItem?
    var profileMixinMenuItem: NSMenuItem?
    private var subscriptionStatusMenuItem: NSMenuItem?
    private var subscriptionStatusSeparator: NSMenuItem?
    private var localProxyProviderSubscriptionInfoCache: [String: SubscriptionInfo] = [:]
    private var localProxyProviderSubscriptionInfoRequests = Set<String>()
    private var localProxyProviderSubscriptionInfoAttemptTimes: [String: Date] = [:]
    private weak var advancedTunMenuItem: NSMenuItem?
    private weak var bypassChineseAppsMenuItem: NSMenuItem?
    private weak var claudeProxyLockMenuItem: NSMenuItem?
    private struct ClaudeLockRuntimeSettings {
        let enabled: Bool
        let target: String
        let enhanced: Bool
        let mode: ClashProxyMode
    }

    private final class ClaudeLockChange {
        let previous: ClaudeLockRuntimeSettings
        let requested: ClaudeLockRuntimeSettings
        let configName: String
        let wasEnhancedActive: Bool
        let wasRunning: Bool
        var proxyPortAutoSet: Bool
        var proxyWasExternal: Bool
        let persistedMode: ClashProxyMode
        var generation: UInt64
        var restoring = false
        var runtimeTouched = false
        var checkpoint: SystemProxyCheckpoint?

        init(enabled: Bool, target: String, generation: UInt64) {
            persistedMode = ConfigManager.selectOutBoundMode
            previous = ClaudeLockRuntimeSettings(
                enabled: Settings.claudeProxyLockEnabled,
                target: Settings.claudeProxyLockTarget,
                enhanced: Settings.enhancedMode,
                mode: ConfigManager.shared.currentConfig?.mode ?? persistedMode
            )
            requested = ClaudeLockRuntimeSettings(enabled: enabled, target: target,
                                                  enhanced: ClaudeProxyLockPolicy.requiresEnhancedMode(
                                                      lockEnabled: enabled, preferredEnhancedMode: previous.enhanced
                                                  ),
                                                  mode: enabled ? .rule : previous.mode)
            configName = ConfigManager.selectConfigName
            wasEnhancedActive = ConfigManager.shared.isEnhancedModeActive
            wasRunning = ConfigManager.shared.isRunning
            proxyPortAutoSet = ConfigManager.shared.proxyPortAutoSet
            proxyWasExternal = ConfigManager.shared.isProxySetByOtherVariable.value
            self.generation = generation
        }

        var runtimeSettings: ClaudeLockRuntimeSettings {
            restoring ? previous : requested
        }
    }

    private var claudeLockChange: ClaudeLockChange?
    private var claudeLockTransaction: ClaudeProxyLockTransaction?
    private weak var turnOffProxyMenuItem: NSMenuItem?
    var labHelpMenuItems: [NSMenuItem] = []
    private weak var labFeedbackMenuItem: NSMenuItem?
    private weak var labCopyDiagMenuItem: NSMenuItem?
    private weak var labCrashLogsMenuItem: NSMenuItem?
    private weak var labRollbackMenuItem: NSMenuItem?
    private weak var labHelpSeparator: NSMenuItem?

    var disposeBag = DisposeBag()
    var statusItemView: StatusItemViewProtocol!
    var isSpeedTesting = false
    private var activeBenchmarkSession: ApiRequest.BenchmarkSession?

    var runAfterConfigReload: (() -> Void)?
    var isConfigUpdating = false
    private let configUpdateTransaction = ConfigUpdateTransactionCoordinator()
    private var runtimeTransitionStatusID: UUID?
    private var runtimeTransitionMenuItem: NSMenuItem?
    private var runtimeCoreSessionID = UUID()
    private var confirmedRuntimeProfileName: String?
    private var startupConfigurationFailure: (profile: String, reason: String)?
    private var lastConfirmedEnhancedData: Data?
    private var lastConfirmedEnhancedAPIPort: Int?
    private var builtInRecoveryCheckpoint: Data?
    private var builtInRecoveryProfileName: String?
    private var enhancedPreparationProfileName: String?
    private var runtimeValidationOperations = [UUID: RuntimeConfigValidationOperation]()
    private lazy var runtimeConfigTransactions = RuntimeConfigTransactionController(
        directory: URL(fileURLWithPath: kConfigFolderPath).appendingPathComponent(".runtime-transactions", isDirectory: true),
        timeout: 25
    )

    private var activeConfigUpdateID: UUID? {
        configUpdateTransaction.activeID
    }

    private var activeConfigUpdateCompletion: ((ErrorString?) -> Void)?

    private var lastStreamResetTime: Date = .distantPast
    private var pendingStreamResetWork: DispatchWorkItem?
    private var pendingEnhancedModeRefreshWork: DispatchWorkItem?
    private var pendingWakeRecoveryWork: DispatchWorkItem?
    private var pendingStartupProxyRecoveryWork: DispatchWorkItem?
    private var pendingProxyBypassReloadWork: DispatchWorkItem?
    private var startupProxyRecoveryGeneration = 0
    private var wakeRecoveryGeneration = 0
    private var proxyPathNotificationThrottle = ProxyPathNotificationThrottle(interval: 30 * 60)
    private let proxyPathSampler = ProxyPathSampler()
    private var proxyPathWatchdogPolicy = ProxyPathWatchdogPolicy(recoveryCooldown: 30 * 60)
    private var proxyPathWatchdogTimer: Timer?
    private var isProxyPathWatchdogProbing = false
    private static let proxyPathWatchdogInterval: TimeInterval = 120
    private static let proxyPathCheckDelayAfterWake: TimeInterval = 8
    private let wakeRecoveryBreadcrumbLock = NSLock()
    private var wakeRecoveryBreadcrumbToken = 0
    private var wakeRecoveryBreadcrumb = "idle"
    private var startupProxyRecoveryDeadline = Date.distantPast
    private var isStartupProxyRecoveryActive = false
    private var isStartupProxyRecoveryHealthCheckInFlight = false
    private var didLoadInitialConfigForProxyRecovery = false
    private var lastStartupProxyRecoveryDecision: StartupProxyRecoveryDecision?
    private var lastStartupProxyConfigSyncTime = Date.distantPast
    private var startupCoreHandoffRetryAvailable = false
    private var isStartupCoreHandoffRetryInProgress = false
    private var startupHelperRecoveryDisposable: Disposable?
    private var isBuiltInCoreResumeRetryAvailable = false
    private var isWakeEnhancedModeRestarting = false
    // Frozen across retries. Never replace a failed recovery checkpoint with
    // the replacement core's default/first-member selection.
    private var automaticRecoverySelections: [String: String]?
    private var automaticRecoveryConfigName: String?
    private var automaticRecoveryID: UUID?
    private var automaticRecoveryTrigger = "wake-or-network"
    private var deferredAutomaticRecoveryID: UUID?
    private var automaticRecoveryNeedsRetry = false
    private var enhancedModeHealthTimer: Timer?
    private var isEnhancedModeHealthCheckInFlight = false
    private var isCoreCPUStatusCheckInFlight = false
    private var coreCPUStatusRequestGeneration = 0
    private var coreCPUWatchdogPolicy = CoreCPUWatchdogPolicy()
    private var latestTrafficBytesPerSecond = 0
    private var expectedEnhancedDNSPort = 0
    // Enhanced Mode lifecycle state is main-queue confined. Every asynchronous
    // operation captures this generation; disable/termination invalidates it.
    private let enhancedModeLifecycle = EnhancedModeLifecycleCoordinator()
    private var enhancedModeGeneration: UInt64 {
        enhancedModeLifecycle.generation
    }

    /// Menu selection callbacks must not commit across a core handoff, even
    /// when the new core happens to reuse the same controller address.
    private var proxyInteractionEpoch: UInt64 = 0

    var proxySelectionGeneration: UInt64 {
        enhancedModeGeneration &+ proxyInteractionEpoch
    }

    private var deferredConfigUpdateID: UUID?
    private var deferredConfigUpdateWork: DispatchWorkItem?
    private var deferredConfigUpdateCompletion: ((ErrorString?) -> Void)?
    private var selectionMemoryRestoration: ProxySelectionMemoryRestorationController?

    var isConfigUpdateQueued: Bool {
        deferredConfigUpdateID != nil
    }

    var isRestoringProxySelection: Bool {
        selectionMemoryRestoration != nil || automaticRecoverySelections != nil || automaticRecoveryNeedsRetry
    }

    var canSwitchProxyControlScope: Bool {
        ownsRuntimeControl && !isTerminating && !isRestarting && !isConfigUpdating &&
            !isConfigUpdateQueued && !isEnhancedModeTransitionInProgress &&
            !isRestoringProxySelection && !userSystemProxyChangeInProgress &&
            !ProxyGroupSelectionController.isAnyOperationInProgress
    }

    func beginProxyControlScopeChange() -> Bool {
        guard canSwitchProxyControlScope else { return false }
        invalidateProxyInteractionScope(reason: "controller change")
        isCoreConfigSnapshotVerified = false
        return true
    }

    private func invalidateProxyInteractionScope(reason: String) {
        proxyInteractionEpoch &+= 1
        systemProxyAutoRecovery.cancel()
        claudeRuleModeAutoRecovery.cancel()
        selectionMemoryRestoration?.cancel()
        ProxyGroupSelectionController.invalidateAll()
        cancelActiveSpeedTest(reason: reason, refreshMenu: false)
    }

    private func cancelDeferredConfigUpdate(reason: String) {
        deferredConfigUpdateWork?.cancel()
        deferredConfigUpdateWork = nil
        deferredConfigUpdateID = nil
        let completion = deferredConfigUpdateCompletion
        deferredConfigUpdateCompletion = nil
        completion?(reason)
    }

    private func deferConfigUpdate(configName: String?, showNotification: Bool, showError: Bool,
                                   completion: ((ErrorString?) -> Void)?) {
        cancelDeferredConfigUpdate(reason: "Config update was superseded by a newer request.")
        let id = UUID()
        let deadline = Date().addingTimeInterval(40)
        deferredConfigUpdateID = id
        deferredConfigUpdateCompletion = completion
        let poll: () -> Void = { [weak self] in
            self?.retryDeferredConfigUpdate(id: id, deadline: deadline,
                                            configName: configName, showNotification: showNotification, showError: showError)
        }
        let work = DispatchWorkItem(block: poll)
        deferredConfigUpdateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func retryDeferredConfigUpdate(id: UUID, deadline: Date,
                                           configName: String?, showNotification: Bool, showError: Bool) {
        guard deferredConfigUpdateID == id else { return }
        guard ownsRuntimeControl, !isTerminating, !isRestarting, Date() < deadline else {
            cancelDeferredConfigUpdate(reason: "Deferred config update cancelled or timed out.")
            return
        }
        if let recoveryError = automaticRecoveryConfigurationReloadError() {
            cancelDeferredConfigUpdate(reason: recoveryError)
            return
        }
        guard claudeLockChange == nil, !isConfigUpdating, !isRestoringProxySelection,
              !ProxyGroupSelectionController.isAnyOperationInProgress else {
            let work = DispatchWorkItem { [weak self] in
                self?.retryDeferredConfigUpdate(id: id, deadline: deadline,
                                                configName: configName, showNotification: showNotification, showError: showError)
            }
            deferredConfigUpdateWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
            return
        }
        deferredConfigUpdateID = nil
        deferredConfigUpdateWork = nil
        let completion = deferredConfigUpdateCompletion
        deferredConfigUpdateCompletion = nil
        updateConfig(configName: configName, showNotification: showNotification, showError: showError, completeHandler: completion)
    }

    var isEnhancedModeTransitionInProgress: Bool {
        enhancedModeLifecycle.isTransitionInProgress ||
            deferredAutomaticRecoveryID != nil ||
            isWakeEnhancedModeRestarting ||
            isEnhancedModeRuntimeRecoveryPending ||
            isStartupCoreHandoffRetryInProgress || claudeLockChange != nil
    }

    var isEnhancedModeCleanupRequired: Bool {
        EnhancedModeCleanupPolicy.isRequired(
            enhancedModeActive: ConfigManager.shared.isEnhancedModeActive,
            ownershipBlocked: enhancedModeOwnershipBlock != nil
        )
    }

    private var activeEnhancedModeLaunchID: UUID? {
        enhancedModeLifecycle.launchID
    }

    private var activeEnhancedModeCloseID: UUID? {
        enhancedModeLifecycle.closeID
    }

    private var activeEnhancedModeLaunchCompletion: ((String?) -> Void)?
    private var activeEnhancedModeConfigPreparation:
        (launchID: UUID, settlement: ManagedOperationSettlement<EnhancedModeConfigPreparationResult>)?
    private let enhancedModeReadinessLock = NSLock()
    private var enhancedModeLastMissingProxyPorts = [Int]()
    private var latestTrafficUpdateTime = Date.distantPast
    private var consecutiveEnhancedModeHealthFailures = 0
    private var consecutiveEnhancedModeAPIFailures = 0
    private var enhancedModeAPIFailureStartedAt: Date?
    private var consecutiveEnhancedModeDataPlaneFailures = 0
    private var enhancedModeHealthGraceUntil = Date.distantPast
    private var lastEnhancedModeDataPlaneProbeAt = Date.distantPast
    private var lastEnhancedModeDataPlaneRecoveryTime = Date.distantPast
    private var lastCoreCPURecoveryTime = Date.distantPast
    private var lastEnhancedModeRuntimeRecoveryTime = Date.distantPast
    private var isEnhancedModeRuntimeRecoveryPending = false
    // A timed-out or disconnected start request may still have launched a
    // helper-owned process. Keep new starts isolated until status plus a
    // bounded stop proves the request's exact config path is no longer active.
    private var enhancedModeOwnershipBlock: EnhancedModeOwnershipBlock?
    private var isEnhancedModeOwnershipCleanupInFlight = false
    private var activeEnhancedModeClientLaunchID: UUID?
    private var activeEnhancedModeConfigPath: String?
    private(set) var enhancedModeRuntimeHealthSummary = "not checked"
    private(set) var coreCPUWatchdogSummary = "not checked"
    private(set) var wakeRecoveryDiagnosticSummary = "idle"
    private var lastCoreLogRecoveryTime = Date.distantPast
    private var didCompleteStaleEnhancedCoreCleanup = false
    private var didRestartHelperDuringEnhancedLaunch = false
    private var outboundModeRequestSequence = 0
    private var latestOutboundModeRequestID = 0
    private var outboundModeChangeQueue: [OutboundModeChangeRequest] = []
    private var isOutboundModeChangeInFlight = false
    private var desiredOutboundMode: ClashProxyMode?
    private var pendingOutboundModeVerification:
        (requestID: Int, mode: ClashProxyMode, source: OutboundModeChangeSource)?
    private var deferredConfigSyncHandlers: [() -> Void] = []
    private var configSyncRetryWork: DispatchWorkItem?
    private static let enhancedModeRestoreMaxAttempts = 12
    private static let enhancedModeRestoreRetryDelay: TimeInterval = 5
    private static let wakeRecoveryDelay: TimeInterval = 3
    private static let wakeRecoveryRetryDelay: TimeInterval = 2
    private static let wakeRecoveryMaxAttempts = 3
    private static let startupProxyRecoveryWindow: TimeInterval = 90
    private static let startupProxyRecoveryRetryDelay: TimeInterval = 2
    private static let startupProxyRecoveryApplyDelay: TimeInterval = 1
    private static let wakeEnhancedModeRestartMaxAttempts = 3
    private static let enhancedModeHealthInterval: TimeInterval = 15
    private static let enhancedModeHealthFailureThreshold = 3
    private static let enhancedModeAPIActiveTrafficFailureLimit = 6
    private static let enhancedModeAPIActiveTrafficFailureDeadline: TimeInterval = 90
    private static let enhancedModeRuntimeRecoveryCooldown: TimeInterval = 60
    private static let enhancedModeHealthGracePeriod: TimeInterval = 60
    private static let enhancedModeHealthRequestTimeout: TimeInterval = 5
    private static let enhancedModeDataPlaneProbeInterval: TimeInterval = 60
    private static let enhancedModeDataPlaneProbeTimeoutMilliseconds = 5000
    private static let enhancedModeDataPlaneProbeRequestTimeout: TimeInterval = 8
    private static let enhancedModeDataPlaneFailureThreshold = 3
    private static let enhancedModeDataPlaneRecoveryCooldown: TimeInterval = 10 * 60
    private static let coreCPURecoveryCooldown: TimeInterval = 30 * 60
    private static let coreCPUActiveTrafficThreshold = 64 * 1024
    private static let coreCPUActiveTrafficFreshness: TimeInterval = 30
    /// Literal-IP endpoints keep the system-direct baseline independent from
    /// Mihomo DNS. Each endpoint is tested through core DIRECT first and, only
    /// on failure, through ClashFX Networking's generated DIRECT exemption.
    private static let enhancedModeDataPlaneProbeURLs = [
        "http://223.5.5.5/",
        "http://1.1.1.1/cdn-cgi/trace"
    ]
    private static let enhancedModeDNSProbeName = "example.com"
    private static let enhancedModeHelperRestartDelay: TimeInterval = 1
    private static let enhancedModeDiagnosticTimeout: TimeInterval = 8
    private static let enhancedModeHelperRequestTimeout: TimeInterval = 5
    private static let enhancedModeConfigPreparationTimeout: TimeInterval = 30
    private static let tunDNSRestoreTimeout: TimeInterval = 8
    private static let staleEnhancedCoreCleanupTimeout: TimeInterval = 3
    private static let staleEnhancedCoreCleanupMaxAttempts = 3
    private static let staleEnhancedCoreCleanupRetryDelay: TimeInterval = 2
    private static let fatalTunRecoveryCooldown: TimeInterval = 30
    private static let enhancedModeDefaultProxyPort = 7890
    private static let runtimePatchedConfigPath = kConfigFolderPath + ".runtime_config.yaml"

    private lazy var enhancedModeHealthURLSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = Self.enhancedModeDataPlaneProbeRequestTimeout
        configuration.timeoutIntervalForResource = Self.enhancedModeDataPlaneProbeRequestTimeout
        configuration.waitsForConnectivity = false
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: false,
            kCFNetworkProxiesHTTPSEnable as String: false,
            kCFNetworkProxiesSOCKSEnable as String: false,
            kCFNetworkProxiesProxyAutoConfigEnable as String: false,
            kCFNetworkProxiesProxyAutoDiscoveryEnable as String: false
        ]
        return URLSession(configuration: configuration)
    }()

    /// Short-circuits TerminalConfirmAction during self-relaunch so the old
    /// status bar icon does not linger on "Quitting…" beside the new one (#84 #91).
    private var isRestarting = false

    private static let tunDNSServer = "198.18.0.2"

    private lazy var dnsSnapshotStore = TunDNSSnapshotStore(
        defaults: .standard,
        journalURL: URL(fileURLWithPath: kConfigFolderPath).appendingPathComponent(".tun_dns_snapshot.json")
    )
    private var hasSavedDNSInfo: Bool {
        FileManager.default.fileExists(atPath: kConfigFolderPath + ".tun_dns_snapshot.json") ||
            !(UserDefaults.standard.dictionary(forKey: "kSavedDNSInfo") ?? [:]).isEmpty
    }

    private lazy var tunDNSController = TunDNSTransactionController(
        load: { [weak self] in self?.dnsSnapshotStore.load() ?? [:] },
        save: { [weak self] in self?.dnsSnapshotStore.save($0) ?? false },
        log: { Logger.log($0, level: .warning) }
    )
    private let startupCoreRecovery = StartupCoreRecoveryController()

    private var runtimeControlLease: RuntimeControlLease?
    private var runtimeLaunchBlocked = true
    private var wakeSystemProxyRecoveryRequested = false
    private var startupSystemProxyHealthVerified = false
    private var userSystemProxyChangeInProgress = false
    private var isCoreConfigSnapshotVerified = false

    var ownsRuntimeControl: Bool {
        !runtimeLaunchBlocked && runtimeControlLease?.isHeld == true
    }

    private static func competingRuntimePID() -> Int32? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let identifiers = Set(["com.clashfx.app", Bundle.main.bundleIdentifier ?? "com.clashfx.app"])
        return identifiers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .first { $0.processIdentifier != ownPID && !$0.isTerminated }?.processIdentifier
    }

    private func acquireRuntimeControl() -> Bool {
        guard let lockURL = RuntimeControlLease.productionLockURL() else {
            rejectRuntimeLaunch(message: NSLocalizedString("ClashFX could not obtain exclusive runtime control.", comment: ""))
            return false
        }
        let lease = RuntimeControlLease(lockURL: lockURL)
        switch lease.acquire(existingOwner: { Self.competingRuntimePID() }) {
        case .acquired:
            runtimeControlLease = lease
            runtimeLaunchBlocked = false
            return true
        case .occupied:
            rejectRuntimeLaunch(message: NSLocalizedString(
                "ClashFX is already running. This copy will close to protect the active proxy.", comment: ""
            ))
        case .unavailable:
            rejectRuntimeLaunch(message: NSLocalizedString("ClashFX could not obtain exclusive runtime control.", comment: ""))
        }
        return false
    }

    private func rejectRuntimeLaunch(message: String) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("ClashFX", comment: "")
        alert.informativeText = message
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alert.runModal()
        // The blocked process must skip termination cleanup and shared preferences.
        NSApp.terminate(nil)
    }

    private lazy var systemProxyAutoRecovery: SystemProxyAutoRecoveryController = .init(
        observe: { [weak self] in self?.systemProxyRecoveryObservation() ?? SystemProxyRecoveryObservation(
            scope: "closed", shouldProtect: false, isPaused: true, isReady: false,
            matches: false, ownsRuntime: false
        ) },
        apply: { [weak self] completion in
            guard let self, self.ownsRuntimeControl else { completion(false); return }
            let config = ConfigManager.shared.currentConfig
            let generation = self.proxySelectionGeneration
            let scope = self.systemProxyRecoveryObservation().scope
            Logger.log("System Proxy automatic recovery: applying one coalesced attempt", level: .warning)
            SystemProxyManager.shared.enableProxy(
                port: config?.usedHttpPort ?? 0, socksPort: config?.usedSocksPort ?? 0,
                isCurrent: { [weak self] in
                    guard let self, self.proxySelectionGeneration == generation else { return false }
                    let current = self.systemProxyRecoveryObservation()
                    return current.scope == scope && current.ownsRuntime && current.isReady &&
                        current.shouldProtect && !current.isPaused && !current.matches
                }, complete: completion
            )
        },
        didObserve: { [weak self] observation in
            guard let self, self.ownsRuntimeControl, observation.isReady, !self.isTerminating else { return }
            ConfigManager.shared.isProxySetByOtherVariable.accept(!observation.matches)
            if observation.matches {
                self.wakeSystemProxyRecoveryRequested = false
                if !self.systemProxyAutoRecovery.isSuspended { self.proxySettingMenuItem.toolTip = nil }
            }
        },
        didSuspend: { [weak self] in
            guard let self else { return }
            self.wakeSystemProxyRecoveryRequested = false
            self.proxySettingMenuItem.toolTip = NSLocalizedString(
                "System Proxy recovery paused after repeated conflicts. Click to retry.", comment: ""
            )
            Logger.log("System Proxy automatic recovery suspended after repeated conflicts; waiting for an explicit retry", level: .warning)
            if self.isStartupProxyRecoveryActive {
                self.finishStartupProxyRecovery(generation: self.startupProxyRecoveryGeneration,
                                                success: false, reason: "repeated system proxy conflicts")
            }
        }
    )

    /// Rule-mode protection uses the same bounded recovery machinery as System Proxy.
    /// A failed PATCH followed by syncConfig must not recursively retry forever.
    private lazy var claudeRuleModeAutoRecovery: SystemProxyAutoRecoveryController = .init(
        observe: { [weak self] in
            guard let self else { return SystemProxyRecoveryObservation(
                scope: "closed-rule", shouldProtect: false, isPaused: true, isReady: false,
                matches: false, ownsRuntime: false
            ) }
            return SystemProxyRecoveryObservation(
                scope: "rule|\(self.proxySelectionGeneration)|\(ConfigManager.selectConfigName)|\(ConfigManager.apiUrl)",
                shouldProtect: Settings.claudeProxyLockEnabled && RemoteControlManager.selectConfig == nil,
                isPaused: false,
                isReady: self.isCoreConfigSnapshotVerified && ConfigManager.shared.isRunning &&
                    !self.isConfigUpdating && !self.isRestoringProxySelection &&
                    !self.isEnhancedModeTransitionInProgress && !self.isTerminating && !self.isRestarting &&
                    !self.isOutboundModeChangeInFlight && self.outboundModeChangeQueue.isEmpty,
                matches: ConfigManager.shared.currentConfig?.mode == .rule,
                ownsRuntime: self.ownsRuntimeControl && Self.competingRuntimePID() == nil
            )
        },
        apply: { [weak self] done in
            guard let self, self.ownsRuntimeControl, Settings.claudeProxyLockEnabled,
                  self.claudeLockChange == nil, !self.isTerminating, !self.isRestarting else { done(false); return }
            self.enqueueOutboundModeChange(mode: .rule, source: .configReload,
                                           closeConnections: false, completion: done)
        },
        didObserve: { _ in },
        didSuspend: {
            Logger.log("Claude Proxy Lock Rule-mode recovery suspended after repeated failures; waiting for explicit retry", level: .error)
        }
    )

    private func systemProxyRecoveryObservation() -> SystemProxyRecoveryObservation {
        let config = ConfigManager.shared.currentConfig
        let wantsProxy = ConfigManager.shared.proxyPortAutoSet
        let owner = ownsRuntimeControl && Self.competingRuntimePID() == nil
        return SystemProxyRecoveryObservation(
            scope: "\(ConfigManager.selectConfigName)|\(RemoteControlManager.selectConfig?.uuid ?? "local")|\(config?.usedHttpPort ?? 0)|\(config?.usedSocksPort ?? 0)|\(Settings.claudeProxyLockEnabled)",
            shouldProtect: wantsProxy && (Settings.claudeProxyLockEnabled || wakeSystemProxyRecoveryRequested ||
                (isStartupProxyRecoveryActive && startupSystemProxyHealthVerified)),
            isPaused: ConfigManager.shared.proxyShouldPaused.value,
            isReady: isCoreConfigSnapshotVerified && ConfigManager.shared.isRunning && RemoteControlManager.selectConfig == nil &&
                confirmedRuntimeProfileName != nil &&
                PrivilegedHelperManager.shared.isHelperCheckFinished.value &&
                NetworkChangeNotifier.getPrimaryInterface() != nil &&
                (config?.usedHttpPort ?? 0) > 0 && (config?.usedSocksPort ?? 0) > 0 &&
                (!isStartupProxyRecoveryActive || startupSystemProxyHealthVerified) &&
                !isConfigUpdating && !isRestoringProxySelection && !userSystemProxyChangeInProgress &&
                !isEnhancedModeTransitionInProgress && claudeLockChange == nil &&
                (!Settings.claudeProxyLockEnabled || config?.mode == .rule) &&
                !isTerminating && !isRestarting,
            matches: NetworkChangeNotifier.isCurrentSystemSetToClash(), ownsRuntime: owner
        )
    }

    private func resetSystemProxyAutoRecovery() {
        proxySettingMenuItem?.toolTip = nil
        systemProxyAutoRecovery.reset()
        claudeRuleModeAutoRecovery.reset()
    }

    func requestSystemProxyAutoRecovery(afterWake: Bool = false) {
        guard ownsRuntimeControl, !isTerminating else { return }
        if afterWake { wakeSystemProxyRecoveryRequested = true }
        systemProxyAutoRecovery.request()
        claudeRuleModeAutoRecovery.request()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard acquireRuntimeControl() else { return }
        Settings.migrateBenchmarkSettingsForInstallation()
        Logger.log("applicationWillFinishLaunching")
        signal(SIGPIPE, SIG_IGN)
        // crash recorder
        failLaunchProtect()
        NSAppleEventManager.shared()
            .setEventHandler(self,
                             andSelector: #selector(handleURL(event:reply:)),
                             forEventClass: AEEventClass(kInternetEventClass),
                             andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ownsRuntimeControl else { return }
        Paths.migrateFromLegacyIfNeeded()
        Logger.log("applicationDidFinishLaunching")
        Logger.log("Appversion: \(AppVersionUtil.currentVersion) \(AppVersionUtil.currentBuild)")
        ProcessInfo.processInfo.disableSuddenTermination()
        // setup menu item first
        statusItem = NSStatusBar.system.statusItem(withLength: statusItemLengthWithSpeed)
        statusItem.autosaveName = "com.clashfx.app.statusItem"
        statusItemView = StatusItemView.create(statusItem: statusItem)
        statusItemView.updateSize(width: statusItemLengthWithSpeed)
        statusMenu.delegate = self
        statusItem.menu = statusMenu
        AppLogoTool.applyLogo()
        NotificationCenter.default.addObserver(
            forName: Settings.labChannelDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            AppLogoTool.applyLogo()
        }
        setupStatusMenuItemData()
        installTurnOffProxyMenuItem()
        installAdvancedTunMenuItem()
        installBypassChineseAppsMenuItem()
        installClaudeProxyLockMenuItem()
        DispatchQueue.main.async {
            self.postFinishLaunching()
        }
    }

    func postFinishLaunching() {
        guard ownsRuntimeControl else { return }
        Logger.log("postFinishLaunching")
        defer {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                self.checkMenuIconVisable()
            }
        }
        if #unavailable(macOS 10.15) {
            // dashboard is not support in macOS 10.15 below
            dashboardMenuItem.isHidden = true
            connectionsMenuItem.isHidden = true
        }
        AppVersionUtil.showUpgradeAlert()
        ICloudManager.shared.setup()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onICloudConfigStorageDidChange),
            name: .iCloudConfigStorageDidChange,
            object: nil
        )

        if WebPortalManager.hasWebProtal {
            WebPortalManager.shared.addWebProtalMenuItem(&statusMenu)
        }
        setupLanguageMenu()
        setupConfigEditorMenuItem()
        setupProfileMixinMenuItem()
        // 启用自动更新检查（使用fork项目的GitHub Pages）
        AutoUpgradeManager.shared.setup()
        AutoUpgradeManager.shared.setupCheckForUpdatesMenuItem(checkForUpdateMenuItem)
        installLabHelpMenuItems()
        // install proxy helper
        _ = ClashResourceManager.check()
        PrivilegedHelperManager.shared.checkInstall()
        ConfigFileManager.copySampleConfigIfNeed()

        // PFMoveToApplicationsFolderIfNecessary() — disabled: App Translocation breaks path detection for ad-hoc signed builds

        // claer not existed selected model
        removeUnExistProxyGroups()

        // clash logger
        if ApiRequest.useDirectApi() {
            Logger.log("setup built in logger/traffic")
            clash_setLogBlock { line, level in
                let clashLevel = ClashLogLevel(rawValue: level ?? "info")
                let message = clashLevel == .error ? RuntimeConfigApplyDiagnostics.sanitize(line ?? "") : (line ?? "")
                Logger.log(message, level: clashLevel ?? .info, function: "")
            }
            clashSetupLogger()

            clash_setTrafficBlock { [weak self] up, down in
                if RemoteControlManager.selectConfig == nil,
                   ConfigManager.shared.isEnhancedModeActive == false {
                    DispatchQueue.main.async {
                        self?.didUpdateTraffic(up: Int(up), down: Int(down))
                    }
                }
            }
            clashSetupTraffic()

        } else {
            Logger.log("do not setup built in logger/traffic, useDirectApi = false")
        }
        // start proxy
        Logger.log("initClashCore")
        initClashCore()
        Logger.log("initClashCore finish")
        setupData()
        prepareStartupProxyRecoveryIfNeeded()
        runAfterConfigReload = { [weak self] in
            if !Settings.builtInApiMode {
                self?.selectAllowLanWithMenory()
            }
        }
        startupCoreRecovery.begin()
        cleanupStaleMihomoCoreOnLaunch { [weak self] cleanupEvidence in
            self?.continueStartupAfterCoreCleanup(cleanupEvidence)
        }

        // start watch config file change
        ConfigManager.watchCurrentConfigFile()

        RemoteConfigManager.shared.migrateLegacyGeneratedRemoteConfigsIfNeeded()

        RemoteConfigManager.shared.autoUpdateCheck()

        setupNetworkNotifier()
        ConnectionAlertService.shared.refresh()
        KeyboardShortCutManager.setup()
        RemoteControlManager.setupMenuItem(separator: externalControlSeparator)
        applyTrayMenuVisibility()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onTrayMenuSettingsChanged),
            name: .trayMenuSettingsChanged,
            object: nil
        )
        RuntimeConfigValidationRunner.failureLogger = { Logger.log($0, level: .warning) }
        startEnhancedModeHealthMonitor()
        startProxyPathWatchdog()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ownsRuntimeControl else { return .terminateNow }
        if isRestarting {
            Logger.log("ClashFX restart: skipping interactive terminate flow")
            return .terminateNow
        }
        return TerminalConfirmAction.run()
    }

    private(set) var isTerminating = false

    func prepareForTerminationCleanup() {
        isTerminating = true
        if let closeID = activeEnhancedModeCloseID {
            Logger.log("[Built-in Handoff] transaction=\(closeID) outcome=cancelled reason=application_quit")
        }
        clearRuntimeTransitionStatus()
        cancelDeferredConfigUpdate(reason: "Config update cancelled: application quit")
        invalidateProxyInteractionScope(reason: "application quit")
        enhancedModeLifecycle.invalidate()
        completeActiveEnhancedModeLaunch("Enhanced Mode launch cancelled: application quit")
        cancelConfigUpdateForLifecycle("application quit")
        SystemProxyManager.shared.prepareForTermination()
        cancelActiveSpeedTest(reason: "application quit", refreshMenu: false)
        pendingStartupProxyRecoveryWork?.cancel()
        pendingStartupProxyRecoveryWork = nil
        isStartupProxyRecoveryActive = false
        startupHelperRecoveryDisposable?.dispose()
        startupHelperRecoveryDisposable = nil
        startupCoreRecovery.cancel()
        pendingWakeRecoveryWork?.cancel()
        pendingWakeRecoveryWork = nil
        wakeRecoveryGeneration += 1
        enhancedModeHealthTimer?.invalidate()
        enhancedModeHealthTimer = nil
    }

    func cancelTerminationCleanup() {
        resetSystemProxyAutoRecovery()
        isTerminating = false
        SystemProxyManager.shared.resumeAfterCancelledTermination()
        statusItem.menu = statusMenu
        startEnhancedModeHealthMonitor()
        restoreEnhancedModeIfNeeded()
    }

    private func cancelConfigUpdateForLifecycle(_ reason: String) {
        ApiRequest.cancelRuntimeConfigOperations()
        runtimeValidationOperations.values.forEach { $0.cancel() }
        runtimeValidationOperations.removeAll()
        runtimeConfigTransactions.invalidate()
        guard let transactionID = activeConfigUpdateID else { return }
        finishConfigUpdate(
            transactionID: transactionID,
            error: "Config update cancelled: \(reason)"
        )
    }

    private func finishConfigUpdate(transactionID: UUID, error: ErrorString?) {
        guard configUpdateTransaction.finish(id: transactionID) else { return }
        clearRuntimeTransitionStatus(id: transactionID)
        let completion = activeConfigUpdateCompletion
        activeConfigUpdateCompletion = nil
        isConfigUpdating = false
        clashResumeCallbacks()
        requestSystemProxyAutoRecovery()
        completion?(error)
    }

    private func completeActiveEnhancedModeLaunch(_ error: String) {
        let completion = activeEnhancedModeLaunchCompletion
        activeEnhancedModeLaunchCompletion = nil
        completion?(error)
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        guard ownsRuntimeControl else { return }
        systemProxyAutoRecovery.cancel()
        claudeRuleModeAutoRecovery.cancel()
        UserDefaults.standard.set(0, forKey: "launch_fail_times")
        Logger.log("ClashFX will terminate")
        enhancedModeLifecycle.cancelRestore()
        pendingStartupProxyRecoveryWork?.cancel()
        pendingStartupProxyRecoveryWork = nil
        isStartupProxyRecoveryActive = false
        pendingWakeRecoveryWork?.cancel()
        pendingWakeRecoveryWork = nil
        wakeRecoveryGeneration += 1
        enhancedModeHealthTimer?.invalidate()
        enhancedModeHealthTimer = nil
        proxyPathWatchdogTimer?.invalidate()
        proxyPathWatchdogTimer = nil
        // Fallback: TerminalCleanUpAction.run() already handles Enhanced Mode cleanup
        // in the normal quit path. This guard only fires if applicationWillTerminate
        // is reached without going through TerminalCleanUpAction (e.g. forced termination).
        if isEnhancedModeCleanupRequired, !isRestarting, !isTerminating {
            cleanupEnhancedModeForTermination { error in
                if let error {
                    Logger.log("Termination fallback could not confirm Enhanced Mode cleanup: \(error)", level: .error)
                }
            }
        }
        if !Settings.claudeProxyLockEnabled, !isRestarting, !isTerminating,
           NetworkChangeNotifier.isCurrentSystemSetToClash(looser: true) ||
           NetworkChangeNotifier.hasInterfaceProxySetToClash() {
            Logger.log("Need Reset Proxy Setting again", level: .error)
            SystemProxyManager.shared.disableProxy()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if flag {
            sender.windows
                .filter(\.isVisible)
                .forEach { $0.makeKeyAndOrderFront(nil) }
        }
        return false
    }

    func checkMenuIconVisable() {
        guard let button = statusItem.button else { assertionFailure(); return }
        guard let window = button.window else { assertionFailure(); return }
        let buttonRect = button.convert(button.bounds, to: nil)
        let onScreenRect = window.convertToScreen(buttonRect)
        var leftScreenX: CGFloat = 0
        for screen in NSScreen.screens where screen.frame.origin.x < leftScreenX {
            leftScreenX = screen.frame.origin.x
        }
        let isMenuIconHidden = onScreenRect.midX < leftScreenX

        var isCoverdByNotch = false
        if #available(macOS 12, *), NSScreen.screens.count == 1, let screen = NSScreen.screens.first {
            // 修复 macOS 15+ 兼容性：添加额外的安全检查
            // auxiliaryTopLeftArea 和 auxiliaryTopRightArea 在某些情况下可能为 nil
            if let leftArea = screen.auxiliaryTopLeftArea, let rightArea = screen.auxiliaryTopRightArea {
                // 添加额外的尺寸验证，避免无效的 CGRect 导致崩溃
                if leftArea.width > 0 && rightArea.width > 0 && leftArea.maxX < rightArea.minX {
                    if onScreenRect.minX > leftArea.maxX, onScreenRect.maxX < rightArea.minX {
                        isCoverdByNotch = true
                    }
                }
            }
        }

        Logger.log("checkMenuIconVisable: \(onScreenRect) \(leftScreenX), hidden: \(isMenuIconHidden), coverd by notch:\(isCoverdByNotch)")

        if isMenuIconHidden || isCoverdByNotch, !Settings.disableMenubarNotice {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("The status icon is coverd or hide by other app.", comment: "")
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Never show again", comment: ""))
            if alert.runModal() == .alertSecondButtonReturn {
                Settings.disableMenubarNotice = true
            }
        }
    }

    func setupStatusMenuItemData() {
        showNetSpeedIndicatorMenuItem.title = NSLocalizedString("Show Proxy Speed", comment: "")
        updateExternalResourceMenuItem.title = NSLocalizedString("Update Rule and Proxy Resources", comment: "")
        ConfigManager.shared
            .showNetSpeedIndicatorObservable
            .bind { [weak self] show in
                guard let self = self else { return }
                self.showNetSpeedIndicatorMenuItem.state = (show ?? true) ? .on : .off
                self.statusItemView.showSpeedContainer(show: show ?? true)
                let statusItemLength = self.statusItemView.preferredWidth
                self.statusItem.length = statusItemLength
                self.statusItemView.updateSize(width: statusItemLength)
            }.disposed(by: disposeBag)

        statusItem.button?.toolTip = trafficToolTip
        statusItemView.updateSpeedToolTip(trafficToolTip)

        refreshStatusItemViewStatus()
        enhancedModeMenuItem.state = Settings.enhancedMode ? .on : .off
        bypassChineseAppsMenuItem?.state = Settings.bypassChineseApps ? .on : .off
        setupMenuShortcutDisplay()
        installSubscriptionStatusMenuItemIfNeeded()
        refreshSubscriptionStatusMenuItem()
    }

    private var trafficToolTip: String {
        NSLocalizedString(
            "Shows traffic that passes through ClashFX's local proxy or Enhanced Mode, not total system traffic.",
            comment: ""
        )
    }

    private func beginRuntimeTransitionStatus(_ message: String, id: UUID) {
        runtimeTransitionStatusID = id
        updateRuntimeTransitionStatus(message, id: id)
    }

    private func updateRuntimeTransitionStatus(_ message: String, id: UUID) {
        guard runtimeTransitionStatusID == id else { return }
        if runtimeTransitionMenuItem == nil {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.isEnabled = false
            statusMenu.insertItem(item, at: 0)
            runtimeTransitionMenuItem = item
        }
        runtimeTransitionMenuItem?.title = message
        runtimeTransitionMenuItem?.isHidden = false
        statusItem.button?.toolTip = message
        statusItemView.updateSpeedToolTip(message)
    }

    private func clearRuntimeTransitionStatus(id: UUID? = nil) {
        guard let activeID = runtimeTransitionStatusID, id == nil || id == activeID else { return }
        runtimeTransitionStatusID = nil
        runtimeTransitionMenuItem?.isHidden = true
        statusItem.button?.toolTip = trafficToolTip
        statusItemView.updateSpeedToolTip(trafficToolTip)
    }

    private func setupMenuShortcutDisplay() {
        proxySettingMenuItem.setShortcut(for: .toggleSystemProxyMode)
        copyExportCommandMenuItem.setShortcut(for: .copyShellCommand)
        copyExportCommandExternalMenuItem.setShortcut(for: .copyExternalShellCommand)
        proxyModeDirectMenuItem.setShortcut(for: .modeDirect)
        proxyModeRuleMenuItem.setShortcut(for: .modeRule)
        proxyModeGlobalMenuItem.setShortcut(for: .modeGlobal)
        enhancedModeMenuItem.setShortcut(for: .toggleEnhancedMode)
        showLogMenuItem.setShortcut(for: .log)
        dashboardMenuItem.setShortcut(for: .dashboard)
        benchmarkMenuItem.setShortcut(for: .benchmark)
        connectionsMenuItem.setShortcut(for: .nativeDashboard)
    }

    private func refreshStatusItemViewStatus(systemProxyActive: Bool? = nil) {
        let activeSystemProxy = systemProxyActive ?? (
            ConfigManager.shared.proxyPortAutoSet &&
                !ConfigManager.shared.isProxySetByOtherVariable.value &&
                !ConfigManager.shared.proxyShouldPaused.value
        )
        statusItemView.updateViewStatus(enableProxy: activeSystemProxy || ConfigManager.shared.isEnhancedModeActive)
    }

    private func installSubscriptionStatusMenuItemIfNeeded() {
        guard subscriptionStatusMenuItem == nil else { return }
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.isHidden = true
        let separator = NSMenuItem.separator()
        separator.isHidden = true
        statusMenu.insertItem(item, at: 0)
        statusMenu.insertItem(separator, at: 1)
        subscriptionStatusMenuItem = item
        subscriptionStatusSeparator = separator
    }

    func refreshSubscriptionStatusMenuItem() {
        guard let item = subscriptionStatusMenuItem,
              let separator = subscriptionStatusSeparator else { return }
        guard Settings.trayMenuShowSubscriptionInfo else {
            hideSubscriptionStatusMenuItem(item: item, separator: separator)
            return
        }

        let activeName = ConfigManager.selectConfigName
        let activeRemote = RemoteConfigManager.shared.configs.first { $0.name == activeName }
        let info = activeRemote?.subscriptionInfo ?? localProxyProviderSubscriptionInfoCache[activeName]

        guard let info,
              let summary = SubscriptionInfoFormatter.menuSubtitle(for: info),
              let fullSummary = SubscriptionInfoFormatter.fullMenuSubtitle(for: info) else {
            hideSubscriptionStatusMenuItem(item: item, separator: separator)
            refreshLocalProxyProviderSubscriptionStatus(configName: activeName)
            return
        }

        item.attributedTitle = SubscriptionInfoFormatter.statusRowAttributedTitle(
            name: activeName,
            summary: summary
        )
        item.toolTip = SubscriptionInfoFormatter.statusRowTooltip(
            name: activeName,
            summary: fullSummary
        )
        item.isHidden = false
        separator.isHidden = false
    }

    private func hideSubscriptionStatusMenuItem(item: NSMenuItem, separator: NSMenuItem) {
        item.attributedTitle = NSAttributedString(string: "")
        item.title = ""
        item.toolTip = nil
        item.isHidden = true
        separator.isHidden = true
    }

    private func refreshLocalProxyProviderSubscriptionStatus(configName: String) {
        guard !RemoteConfigManager.shared.configs.contains(where: { $0.name == configName }) else { return }
        guard !localProxyProviderSubscriptionInfoRequests.contains(configName) else { return }
        if let lastAttempt = localProxyProviderSubscriptionInfoAttemptTimes[configName],
           Date().timeIntervalSince(lastAttempt) < Settings.configAutoUpdateInterval {
            return
        }

        localProxyProviderSubscriptionInfoRequests.insert(configName)
        localProxyProviderSubscriptionInfoAttemptTimes[configName] = Date()

        ConfigManager.getConfigPath(configName: configName) { [weak self] path in
            DispatchQueue.global(qos: .utility).async {
                guard let yaml = try? String(contentsOfFile: path, encoding: .utf8),
                      let providerURL = Self.firstRemoteProxyProviderURL(in: yaml) else {
                    DispatchQueue.main.async {
                        self?.localProxyProviderSubscriptionInfoRequests.remove(configName)
                    }
                    return
                }

                let providerConfig = RemoteConfigModel(url: providerURL.absoluteString, name: configName)
                RemoteConfigManager.getRemoteConfigData(config: providerConfig) { providerBody, _, providerHeaders in
                    let headerInfo = RemoteConfigManager.parseSubscriptionUserinfoHeader(providerHeaders)
                    let bodyInfo = providerBody.flatMap(RemoteConfigManager.parseSubscriptionInfoFromBody)
                    let info = SubscriptionInfo.merging(primary: headerInfo, fallback: bodyInfo)

                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.localProxyProviderSubscriptionInfoRequests.remove(configName)
                        if let info {
                            self.localProxyProviderSubscriptionInfoCache[configName] = info
                        }
                        if ConfigManager.selectConfigName == configName {
                            self.refreshSubscriptionStatusMenuItem()
                        }
                    }
                }
            }
        }
    }

    private static func firstRemoteProxyProviderURL(in yaml: String) -> URL? {
        guard let document = try? ConfigDocument.loadFromYAML(yaml) else { return nil }
        for (_, provider) in document.proxyProviders {
            guard let dict = provider as? [String: Any],
                  let type = (dict["type"] as? String)?.lowercased(),
                  ["http", "https"].contains(type),
                  let rawURL = dict["url"] as? String,
                  let url = URL(string: rawURL),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                continue
            }
            return url
        }
        return nil
    }

    func setupData() {
        SSIDSuspendTool.shared.setup()
        ConfigManager.shared
            .showNetSpeedIndicatorObservable.skip(1)
            .bind {
                _ in
                ApiRequest.shared.resetTrafficStreamApi()
            }.disposed(by: disposeBag)

        Observable
            .merge([ConfigManager.shared.proxyPortAutoSetObservable,
                    ConfigManager.shared.isProxySetByOtherVariable.asObservable(),
                    ConfigManager.shared.proxyShouldPaused.asObservable()])
            .observe(on: MainScheduler.instance)
            .map { _ -> NSControl.StateValue in
                if (ConfigManager.shared.isProxySetByOtherVariable.value || ConfigManager.shared.proxyShouldPaused.value) && ConfigManager.shared.proxyPortAutoSet {
                    return .mixed
                }
                return ConfigManager.shared.proxyPortAutoSet ? .on : .off
            }.distinctUntilChanged()
            .bind { [weak self] status in
                guard let self = self else { return }
                self.proxySettingMenuItem.state = status
                self.refreshStatusItemViewStatus(systemProxyActive: status == .on)
            }.disposed(by: disposeBag)

        let configObservable = ConfigManager.shared
            .currentConfigVariable
            .asObservable()
        Observable.zip(configObservable, configObservable.skip(1))
            .filter { _, new in return new != nil }
            .observe(on: MainScheduler.instance)
            .bind { [weak self] old, config in
                guard let self = self, let config = config else { return }
                self.proxyModeDirectMenuItem.state = .off
                self.proxyModeGlobalMenuItem.state = .off
                self.proxyModeRuleMenuItem.state = .off

                switch config.mode {
                case .direct: self.proxyModeDirectMenuItem.state = .on
                case .global: self.proxyModeGlobalMenuItem.state = .on
                case .rule: self.proxyModeRuleMenuItem.state = .on
                }
                self.allowFromLanMenuItem.state = config.allowLan ? .on : .off

                self.proxyModeMenuItem.title = "\(NSLocalizedString("Proxy Mode", comment: "")) (\(config.mode.name))"

                if old?.usedHttpPort != config.usedHttpPort || old?.usedSocksPort != config.usedSocksPort {
                    Logger.log("port config updated,new: \(config.usedHttpPort),\(config.usedSocksPort)")
                    if ConfigManager.shared.proxyPortAutoSet {
                        self.wakeSystemProxyRecoveryRequested = true
                        self.requestSystemProxyAutoRecovery()
                    }
                }

                self.httpPortMenuItem.title = "Http Port: \(config.usedHttpPort)"
                self.socksPortMenuItem.title = "Socks Port: \(config.usedSocksPort)"
                self.apiPortMenuItem.title = "Api Port: \(ConfigManager.shared.apiPort)"
                self.ipMenuItem.title = "IP: \(NetworkChangeNotifier.getPrimaryIPAddress() ?? "")"

                if RemoteControlManager.selectConfig == nil {
                    ClashStatusTool.checkPortConfig(cfg: config)
                }

            }.disposed(by: disposeBag)

        LaunchAtLogin.shared
            .isEnableVirable
            .asObservable()
            .subscribe(onNext: { [weak self] enable in
                guard let self = self else { return }
                self.autoStartMenuItem.state = enable ? .on : .off
            }).disposed(by: disposeBag)

        remoteConfigAutoupdateMenuItem.state = RemoteConfigManager.autoUpdateEnable ? .on : .off

        if !PrivilegedHelperManager.shared.isHelperCheckFinished.value {
            proxySettingMenuItem.target = nil
            PrivilegedHelperManager.shared.isHelperCheckFinished
                .filter { $0 }
                .take(1)
                .observe(on: MainScheduler.instance)
                .subscribe { [weak self] _ in
                    guard let self = self else { return }
                    self.proxySettingMenuItem.target = self
                }.disposed(by: disposeBag)
        }
    }

    private func prepareStartupProxyRecoveryIfNeeded() {
        guard ConfigManager.shared.proxyPortAutoSet,
              !ConfigManager.shared.proxyShouldPaused.value,
              !Settings.enhancedMode else {
            return
        }

        startupSystemProxyHealthVerified = false
        startupProxyRecoveryGeneration += 1
        startupProxyRecoveryDeadline = Date().addingTimeInterval(Self.startupProxyRecoveryWindow)
        isStartupProxyRecoveryActive = true
        isStartupProxyRecoveryHealthCheckInFlight = false
        didLoadInitialConfigForProxyRecovery = false
        lastStartupProxyRecoveryDecision = nil
        lastStartupProxyConfigSyncTime = .distantPast
        Logger.log("Startup proxy recovery: waiting for initial config and network")
        scheduleStartupProxyRecovery(after: 0)
    }

    private func completeInitialConfigLoadForProxyRecovery(error: ErrorString?) {
        guard isStartupProxyRecoveryActive else { return }
        if let error {
            finishStartupProxyRecovery(
                generation: startupProxyRecoveryGeneration,
                success: false,
                reason: "initial config failed: \(error)"
            )
            return
        }

        didLoadInitialConfigForProxyRecovery = true
        lastStartupProxyConfigSyncTime = Date()
        syncConfig { [weak self] in
            self?.scheduleStartupProxyRecovery(after: 0)
        }
        scheduleStartupProxyRecovery(after: 0)
    }

    private func startupProxyRecoveryObservation() -> StartupProxyRecoveryObservation {
        let config = ConfigManager.shared.currentConfig
        return StartupProxyRecoveryObservation(
            wantsSystemProxy: ConfigManager.shared.proxyPortAutoSet,
            proxyPaused: ConfigManager.shared.proxyShouldPaused.value,
            enhancedModeActive: Settings.enhancedMode || ConfigManager.shared.isEnhancedModeActive,
            initialConfigLoaded: didLoadInitialConfigForProxyRecovery,
            coreRunning: ConfigManager.shared.isRunning,
            httpPort: config?.usedHttpPort ?? 0,
            socksPort: config?.usedSocksPort ?? 0,
            helperReady: PrivilegedHelperManager.shared.isHelperCheckFinished.value,
            primaryInterfaceReady: NetworkChangeNotifier.getPrimaryInterface() != nil
        )
    }

    private func scheduleStartupProxyRecovery(after delay: TimeInterval) {
        guard isStartupProxyRecoveryActive else { return }
        let generation = startupProxyRecoveryGeneration
        guard Date() < startupProxyRecoveryDeadline else {
            finishStartupProxyRecovery(
                generation: generation,
                success: false,
                reason: "timed out waiting for a usable core, helper, network, and system proxy"
            )
            return
        }

        pendingStartupProxyRecoveryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.attemptStartupProxyRecovery(generation: generation)
        }
        pendingStartupProxyRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attemptStartupProxyRecovery(generation: Int) {
        guard isStartupProxyRecoveryActive,
              generation == startupProxyRecoveryGeneration else {
            return
        }
        guard Date() < startupProxyRecoveryDeadline else {
            finishStartupProxyRecovery(
                generation: generation,
                success: false,
                reason: "timed out before system proxy recovery completed"
            )
            return
        }

        let decision = StartupProxyRecoveryPolicy.decide(startupProxyRecoveryObservation())
        if decision != lastStartupProxyRecoveryDecision {
            Logger.log("Startup proxy recovery: \(decision)", level: .debug)
            lastStartupProxyRecoveryDecision = decision
        }

        switch decision {
        case .stop:
            finishStartupProxyRecovery(
                generation: generation,
                success: true,
                reason: "system proxy is no longer requested",
                updateVerifiedProxyState: false
            )
        case .waitForConfig:
            if didLoadInitialConfigForProxyRecovery,
               Date().timeIntervalSince(lastStartupProxyConfigSyncTime) >= 5 {
                lastStartupProxyConfigSyncTime = Date()
                syncConfig { [weak self] in
                    self?.scheduleStartupProxyRecovery(after: 0)
                }
            }
            scheduleStartupProxyRecovery(after: Self.startupProxyRecoveryRetryDelay)
        case .waitForCore, .waitForHelper, .waitForNetwork:
            scheduleStartupProxyRecovery(after: Self.startupProxyRecoveryRetryDelay)
        case .verifyAndApply:
            verifyAndApplyStartupSystemProxy(generation: generation)
        }
    }

    private func verifyAndApplyStartupSystemProxy(generation: Int) {
        guard !isStartupProxyRecoveryHealthCheckInFlight else {
            scheduleStartupProxyRecovery(after: Self.startupProxyRecoveryRetryDelay)
            return
        }
        isStartupProxyRecoveryHealthCheckInFlight = true

        checkCoreHealthAfterWake { [weak self] health in
            DispatchQueue.main.async {
                guard let self,
                      self.isStartupProxyRecoveryActive,
                      generation == self.startupProxyRecoveryGeneration else {
                    return
                }
                self.isStartupProxyRecoveryHealthCheckInFlight = false

                guard case .healthy = health else {
                    if case let .unhealthy(reason) = health {
                        Logger.log(
                            "Startup proxy recovery: core not ready: \(reason)",
                            level: .warning
                        )
                    }
                    self.scheduleStartupProxyRecovery(after: Self.startupProxyRecoveryRetryDelay)
                    return
                }

                guard StartupProxyRecoveryPolicy.decide(
                    self.startupProxyRecoveryObservation()
                ) == .verifyAndApply else {
                    self.scheduleStartupProxyRecovery(after: 0)
                    return
                }

                if NetworkChangeNotifier.isCurrentSystemSetToClash() {
                    self.finishStartupProxyRecovery(
                        generation: generation,
                        success: true,
                        reason: "system proxy verified",
                        updateVerifiedProxyState: true
                    )
                    return
                }

                guard ConfigManager.shared.currentConfig != nil else {
                    self.scheduleStartupProxyRecovery(after: Self.startupProxyRecoveryRetryDelay)
                    return
                }
                Logger.log(
                    "Startup proxy recovery: applying system proxy on ready network",
                    level: .warning
                )
                self.startupSystemProxyHealthVerified = true
                self.requestSystemProxyAutoRecovery()
                self.scheduleStartupProxyRecovery(after: Self.startupProxyRecoveryApplyDelay)
            }
        }
    }

    private func finishStartupProxyRecovery(
        generation: Int,
        success: Bool,
        reason: String,
        updateVerifiedProxyState: Bool = false
    ) {
        guard isStartupProxyRecoveryActive,
              generation == startupProxyRecoveryGeneration else {
            return
        }
        pendingStartupProxyRecoveryWork?.cancel()
        pendingStartupProxyRecoveryWork = nil
        isStartupProxyRecoveryActive = false
        isStartupProxyRecoveryHealthCheckInFlight = false
        lastStartupProxyRecoveryDecision = nil

        if success {
            if updateVerifiedProxyState {
                ConfigManager.shared.isProxySetByOtherVariable.accept(false)
                refreshStatusItemViewStatus()
            }
            Logger.log("Startup proxy recovery completed: \(reason)")
        } else {
            Logger.log("Startup proxy recovery failed: \(reason)", level: .error)
        }
    }

    func setupNetworkNotifier() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            NetworkChangeNotifier.start()
        }

        NotificationCenter.default.rx.notification(.systemNetworkStatusDidChange)
            .observe(on: MainScheduler.instance)
            .bind { [weak self] _ in
                guard let self, !self.isTerminating else { return }
                if self.startupCoreHandoffRetryAvailable, NetworkChangeNotifier.getPrimaryInterface() != nil {
                    self.retryStartupCoreHandoff(resetRecoveryBudget: true)
                }
                self.requestSystemProxyAutoRecovery()
            }.disposed(by: disposeBag)

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(resetProxySettingOnWakeupFromSleep),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(abandonWakeRecoveryOnSleep),
            name: NSWorkspace.willSleepNotification, object: nil
        )

        NotificationCenter
            .default
            .rx
            .notification(.systemNetworkStatusIPUpdate).map { _ in
                NetworkChangeNotifier.getPrimaryIPAddress(allowIPV6: false)
            }
            .startWith(NetworkChangeNotifier.getPrimaryIPAddress(allowIPV6: false))
            .distinctUntilChanged()
            .skip(1)
            .filter { $0 != nil }
            .observe(on: MainScheduler.instance)
            .debounce(.seconds(5), scheduler: MainScheduler.instance).bind { [weak self] _ in
                guard self?.isTerminating == false else { return }
                if self?.isStartupProxyRecoveryActive == true {
                    self?.scheduleStartupProxyRecovery(after: 0.1)
                }
                self?.healthCheckOnNetworkChange()
                if Settings.enhancedMode || ConfigManager.shared.isEnhancedModeActive {
                    Logger.log("Network change: scheduling Enhanced Mode recovery check")
                    self?.scheduleWakeRecovery()
                }
            }.disposed(by: disposeBag)

        ConfigManager.shared
            .isProxySetByOtherVariable
            .asObservable()
            .filter { _ in ConfigManager.shared.proxyPortAutoSet }
            .distinctUntilChanged()
            .filter { $0 }
            .filter { _ in !ConfigManager.shared.proxyShouldPaused.value }
            .bind { [weak self] _ in
                guard self?.claudeLockChange == nil else { return }
                guard !Settings.claudeProxyLockEnabled else { return }
                NSUserNotificationCenter.default.postProxyChangeByOtherAppNotice()
            }.disposed(by: disposeBag)

        NotificationCenter
            .default
            .rx
            .notification(.systemNetworkStatusIPUpdate).map { _ in
                NetworkChangeNotifier.getPrimaryIPAddress(allowIPV6: false)
            }.bind { [weak self] _ in
                if !ApiRequest.useDirectApi() {
                    self?.resetStreamApi()
                }
            }.disposed(by: disposeBag)
    }

    func updateProxyList(withMenus menus: [NSMenuItem]) {
        guard !menus.isEmpty else { return }
        let startIndex = statusMenu.items.firstIndex(of: separatorLineTop)! + 1
        sepatatorLineEndProxySelect.isHidden = false
        for each in menus {
            statusMenu.insertItem(each, at: startIndex)
        }
        let removeStart = startIndex + menus.count
        let removeEnd = statusMenu.items.firstIndex(of: sepatatorLineEndProxySelect)!
        for _ in 0 ..< removeEnd - removeStart {
            statusMenu.removeItem(at: removeStart)
        }
    }

    func updateConfigFiles() {
        guard let menu = configSeparatorLine.menu else { return }
        MenuItemFactory.generateSwitchConfigMenuItems {
            items in
            let lineIndex = menu.items.firstIndex(of: self.configSeparatorLine)!
            for _ in 0 ..< lineIndex {
                menu.removeItem(at: 0)
            }
            for item in items.reversed() {
                menu.insertItem(item, at: 0)
            }
            // Apply config-switcher visibility to newly inserted items
            self.applyConfigSwitcherVisibility(
                showConfigSwitcher: Settings.trayMenuShowConfigs && Settings.trayMenuShowConfigSwitcher
            )
        }
    }

    @objc private func onICloudConfigStorageDidChange() {
        ConfigManager.getActiveConfigFilesList { [weak self] configNames in
            guard let self = self else { return }

            self.updateConfigFiles()

            guard !configNames.isEmpty else {
                Logger.log("[iCloud] No configs available after changing storage", level: .warning)
                return
            }

            let usesICloud = ICloudManager.shared.useiCloud.value
            let selectedConfig = ConfigManager.selectConfigName
            let rememberedConfig = ConfigManager.rememberedConfigName(forICloudStorage: usesICloud)
            let configToLoad: String
            if let rememberedConfig, configNames.contains(rememberedConfig) {
                configToLoad = rememberedConfig
            } else if let firstUserConfig = configNames.first(where: { $0 != "config" }) {
                configToLoad = firstUserConfig
            } else {
                configToLoad = configNames[0]
            }

            if configToLoad != selectedConfig {
                Logger.log("[iCloud] Selected config \(selectedConfig) is unavailable after changing storage; switching to \(configToLoad)")
                ConfigManager.selectConfigName = configToLoad
            } else {
                ConfigManager.watchCurrentConfigFile()
            }

            self.updateConfig(configName: configToLoad, showNotification: false)
        }
    }

    func updateLoggingLevel() {
        ApiRequest.updateLogLevel(level: ConfigManager.selectLoggingApiLevel)
        for item in logLevelMenuItem.submenu?.items ?? [] {
            item.state = item.title.lowercased() == ConfigManager.selectLoggingApiLevel.rawValue ? .on : .off
        }
        NotificationCenter.default.post(name: .reloadDashboard, object: nil)
    }

    @discardableResult
    func startProxy() -> String? {
        guard automaticRecoverySelections == nil, !automaticRecoveryNeedsRetry else {
            Logger.log("[Automatic Recovery] stage=blocked outcome=blocked code=builtin-fallback built-in start requires verified recovery or explicit scope change", level: .error)
            return "Built-in start blocked until automatic recovery selections are verified"
        }
        if ConfigManager.shared.isRunning { return nil }
        ApiRequest.cancelRuntimeConfigOperations()
        runtimeConfigTransactions.invalidate()
        runtimeCoreSessionID = UUID()
        isCoreConfigSnapshotVerified = false
        confirmedRuntimeProfileName = nil

        if !Settings.isApiSecretSet {
            if #available(macOS 11.0, *), let password = SecCreateSharedWebCredentialPassword() as? String {
                Settings.apiSecret = password
            } else {
                Settings.apiSecret = UUID().uuidString
            }
        }

        if clash_checkSecret().toString().isEmpty || Settings.overrideConfigSecret {
            clash_setSecret(Settings.apiSecret.goStringBuffer())
        }

        struct StartProxyResp: Codable {
            let externalController: String
            let secret: String
        }

        // setup ui config first — copy bundled dashboard into ~/.config/clashfx/
        // so it passes mihomo's safe-path check (which rejects DerivedData paths)
        if let bundleDashboard = Bundle.main.resourceURL?.appendingPathComponent("dashboard"),
           FileManager.default.fileExists(atPath: bundleDashboard.path) {
            let clashHome = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/clashfx/dashboard")
            let fm = FileManager.default

            if fm.fileExists(atPath: clashHome.path) {
                do {
                    try fm.removeItem(at: clashHome)
                } catch {
                    Logger.log("dashboard removeItem failed: \(error), retrying with chmod", level: .warning)
                    let chmod = Process()
                    chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
                    chmod.arguments = ["-R", "u+rwx", clashHome.path]
                    try? chmod.run()
                    chmod.waitUntilExit()

                    if (try? fm.removeItem(at: clashHome)) == nil {
                        Logger.log("dashboard chmod+remove also failed, renaming old directory", level: .error)
                        let trash = clashHome.deletingLastPathComponent()
                            .appendingPathComponent("dashboard-old-\(ProcessInfo.processInfo.globallyUniqueString)")
                        try? fm.moveItem(at: clashHome, to: trash)
                    }
                }
            }

            do {
                try fm.copyItem(at: bundleDashboard, to: clashHome)
            } catch {
                Logger.log("dashboard copyItem failed: \(error)", level: .error)
            }

            setUIPath(clashHome.path.goStringBuffer())
        }

        Logger.log("Trying start proxy, build-in mode: \(Settings.builtInApiMode), allow lan: \(ConfigManager.allowConnectFromLan) custom port: \(Settings.proxyPort)")

        var apiAddr = ""
        if Settings.apiPort > 0 {
            if Settings.apiPortAllowLan {
                apiAddr = "0.0.0.0:\(Settings.apiPort)"
            } else {
                apiAddr = "127.0.0.1:\(Settings.apiPort)"
            }
        }
        let startRes = run(Settings.builtInApiMode.goObject(),
                           ConfigManager.allowConnectFromLan.goObject(),
                           Settings.enableIPV6.goObject(),
                           GoUint32(Settings.proxyPort),
                           apiAddr.goStringBuffer())?
            .toString() ?? ""
        let jsonData = startRes.data(using: .utf8) ?? Data()
        if let res = try? JSONDecoder().decode(StartProxyResp.self, from: jsonData) {
            let port = res.externalController.components(separatedBy: ":").last ?? "9090"
            ConfigManager.shared.allowExternalControl = !res.externalController.contains("127.0.0.1") && !res.externalController.contains("localhost")
            ConfigManager.shared.apiPort = port
            ConfigManager.shared.apiSecret = res.secret
            ConfigManager.shared.isRunning = true
            if let restoreError = restoreBuiltInRecoveryCheckpoint() {
                ConfigManager.shared.isRunning = false
                isBuiltInCoreResumeRetryAvailable = true
                Logger.log(restoreError, level: .error)
                return restoreError
            }
            isBuiltInCoreResumeRetryAvailable = false
            proxyModeMenuItem.isEnabled = true
            dashboardMenuItem.isEnabled = true
        } else {
            ConfigManager.shared.isRunning = false
            isBuiltInCoreResumeRetryAvailable = true
            proxyModeMenuItem.isEnabled = false
            let reason = RuntimeConfigApplyDiagnostics.displayReason(startRes)
            Logger.log("[Built-in Handoff] stage=start outcome=failed reason=\(reason)", level: .error)
            Self.logPortConflictOwner(reason)
            NSUserNotificationCenter.default.postConfigErrorNotice(msg: reason)
            return reason
        }
        Logger.log("Start proxy done")
        return nil
    }

    func syncConfig(completeHandler: (() -> Void)? = nil) {
        let interactionGeneration = proxySelectionGeneration
        let configName = ConfigManager.selectConfigName
        let readbackIdentity = configSyncReadbackIdentity
        let apiURL = ConfigManager.apiUrl
        let remoteID = RemoteControlManager.selectConfig?.uuid
        let modeRequestSequence = outboundModeRequestSequence
        guard !isOutboundModeChangeInFlight, outboundModeChangeQueue.isEmpty else {
            scheduleConfigSyncRetry(completeHandler: completeHandler)
            return
        }

        ApiRequest.requestConfig { [weak self] config in
            guard let self = self else { return }
            let currentReadbackIdentity = self.configSyncReadbackIdentity
            guard interactionGeneration == self.proxySelectionGeneration,
                  readbackIdentity == currentReadbackIdentity,
                  ConfigManager.selectConfigName == configName, ConfigManager.apiUrl == apiURL,
                  RemoteControlManager.selectConfig?.uuid == remoteID,
                  modeRequestSequence == self.outboundModeRequestSequence,
                  !self.isOutboundModeChangeInFlight,
                  self.outboundModeChangeQueue.isEmpty
            else {
                Logger.log(
                    "Discarded stale config sync after runtime or outbound-mode scope changed",
                    level: .debug
                )
                self.scheduleConfigSyncRetry(completeHandler: completeHandler)
                return
            }

            guard RuntimeConfigReadbackPolicy.canPromoteSyncReadback(
                captured: readbackIdentity,
                current: currentReadbackIdentity,
                transactionBusy: self.runtimeConfigTransactions.isBusy,
                transactionUncertain: self.runtimeConfigTransactions.isUncertain
            ) else {
                completeHandler?()
                return
            }
            self.isCoreConfigSnapshotVerified = true
            ConfigManager.shared.currentConfig = config
            self.requestSystemProxyAutoRecovery()
            self.verifyPendingOutboundMode(using: config, requestSequence: modeRequestSequence)
            if self.claudeLockChange == nil, Settings.claudeProxyLockEnabled {
                self.claudeRuleModeAutoRecovery.request()
            }
            completeHandler?()
        }
    }

    private func scheduleConfigSyncRetry(completeHandler: (() -> Void)?) {
        if let completeHandler {
            deferredConfigSyncHandlers.append(completeHandler)
        }
        guard configSyncRetryWork == nil else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.configSyncRetryWork = nil
            let handlers = self.deferredConfigSyncHandlers
            self.deferredConfigSyncHandlers.removeAll()
            self.syncConfig {
                handlers.forEach { $0() }
            }
        }
        configSyncRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func verifyPendingOutboundMode(
        using config: ClashConfig,
        requestSequence: Int
    ) {
        guard let verification = pendingOutboundModeVerification,
              verification.requestID == requestSequence
        else {
            return
        }
        pendingOutboundModeVerification = nil

        guard config.mode == verification.mode else {
            Logger.log(
                "Outbound mode verification failed: source=\(verification.source.rawValue) " +
                    "requested=\(verification.mode.rawValue) actual=\(config.mode.rawValue)",
                level: .error
            )
            if claudeLockChange == nil { ConfigManager.selectOutBoundMode = config.mode }
            notifyOutboundModeChangeFailure(mode: verification.mode)
            return
        }

        Logger.log(
            "Verified outbound mode: source=\(verification.source.rawValue) " +
                "mode=\(verification.mode.rawValue)"
        )
    }

    func resetStreamApi() {
        let now = Date()
        let minInterval: TimeInterval = 0.5
        pendingStreamResetWork?.cancel()

        let elapsed = now.timeIntervalSince(lastStreamResetTime)
        if elapsed >= minInterval {
            lastStreamResetTime = now
            ApiRequest.shared.delegate = self
            ApiRequest.shared.resetStreamApis()
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.lastStreamResetTime = Date()
                ApiRequest.shared.delegate = self
                ApiRequest.shared.resetStreamApis()
            }
            pendingStreamResetWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (minInterval - elapsed), execute: work)
        }
    }

    func updateConfig(configName: String? = nil,
                      showNotification: Bool = true,
                      showError: Bool = true,
                      completeHandler: ((ErrorString?) -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.updateConfig(
                    configName: configName,
                    showNotification: showNotification,
                    showError: showError,
                    completeHandler: completeHandler
                )
            }
            return
        }
        guard ownsRuntimeControl, !isTerminating, !isRestarting else {
            completeHandler?("Config update cancelled: runtime is unavailable.")
            return
        }
        if let recoveryError = automaticRecoveryConfigurationReloadError() {
            completeHandler?(recoveryError)
            return
        }
        guard RemoteControlManager.selectConfig == nil else {
            completeHandler?("Local config reload is unavailable in remote control mode.")
            return
        }
        if claudeLockChange != nil || isEnhancedModeTransitionInProgress || isConfigUpdating || isRestoringProxySelection || isOutboundModeChangeInFlight || !outboundModeChangeQueue.isEmpty || ProxyGroupSelectionController.isAnyOperationInProgress {
            deferConfigUpdate(configName: configName, showNotification: showNotification, showError: showError, completion: completeHandler)
            return
        }
        // An absent helper process can be one that just exited. Its ports can
        // still be unavailable when a stopped or staging Local core loads.
        let needsPortHandoff = !ConfigManager.shared.isEnhancedModeActive &&
            (!ConfigManager.shared.isRunning || confirmedRuntimeProfileName == nil)
        guard !needsPortHandoff || didCompleteStaleEnhancedCoreCleanup else {
            completeHandler?("Local configuration load is waiting for verified external core cleanup.")
            return
        }
        invalidateProxyInteractionScope(reason: "configuration reload")
        isCoreConfigSnapshotVerified = false

        cancelActiveSpeedTest(reason: "configuration reload", refreshMenu: false)
        isConfigUpdating = true
        clashPauseCallbacks()
        let transactionID = configUpdateTransaction.begin()
        beginRuntimeTransitionStatus(NSLocalizedString("Reloading configuration…", comment: ""), id: transactionID)
        let lifecycleGeneration = enhancedModeGeneration
        let selectionGeneration = proxySelectionGeneration
        let selectedConfig = ConfigManager.selectConfigName
        let config = configName ?? selectedConfig
        let portHandoffDeadline = needsPortHandoff
            ? ProcessInfo.processInfo.systemUptime + RuntimePortHandoffWaiter.defaultTimeout : nil
        activeConfigUpdateCompletion = completeHandler

        let updateIsCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.activeConfigUpdateID == transactionID && self.enhancedModeGeneration == lifecycleGeneration &&
                self.ownsRuntimeControl && !self.isTerminating && !self.isRestarting && RemoteControlManager.selectConfig == nil
        }
        let canStartCore: () -> Bool = { [weak self] in
            updateIsCurrent() && self?.proxySelectionGeneration == selectionGeneration &&
                ConfigManager.selectConfigName == selectedConfig
        }
        let startUpdate: (String?) -> Void = { [weak self] portError in
            guard let self, self.activeConfigUpdateID == transactionID else { return }
            guard canStartCore() else {
                self.finishConfigUpdate(transactionID: transactionID, error: "Config update cancelled: core or profile changed.")
                return
            }
            if let portError {
                self.isBuiltInCoreResumeRetryAvailable = true
                if showError { NSUserNotificationCenter.default.postConfigErrorNotice(msg: portError) }
                self.finishConfigUpdate(transactionID: transactionID, error: portError)
                return
            }
            if !ConfigManager.shared.isRunning {
                self.updateRuntimeTransitionStatus(NSLocalizedString("Restoring local core…", comment: ""), id: transactionID)
            }
            let startupError = self.startProxy()
            guard ConfigManager.shared.isRunning else {
                self.finishConfigUpdate(transactionID: transactionID,
                                        error: startupError ?? "Proxy core could not start; configured port may be unavailable")
                return
            }
            self.requestRuntimeConfigReload(config: config, selectedConfig: configName, showNotification: showNotification,
                                            showError: showError, transactionID: transactionID,
                                            lifecycleGeneration: lifecycleGeneration, portHandoffDeadline: portHandoffDeadline,
                                            handoffIsCurrent: needsPortHandoff ? updateIsCurrent : nil)
        }
        if let portHandoffDeadline, !ConfigManager.shared.isRunning {
            waitForBuiltInProxyPort(deadline: portHandoffDeadline, useStartupOverrides: true,
                                   isCurrent: canStartCore, progressID: transactionID, completion: startUpdate)
        } else {
            startUpdate(nil)
        }
    }

    private func requestRuntimeConfigReload(config: String, selectedConfig: String?, showNotification: Bool, showError: Bool,
                                            transactionID: UUID, lifecycleGeneration: UInt64,
                                            portHandoffDeadline: TimeInterval?, handoffIsCurrent: (() -> Bool)?) {
        let reloadRuntimeScope = runtimeConfigurationScope
        var validatedBaselineID: UUID?
        updateRuntimeTransitionStatus(NSLocalizedString("Reloading configuration…", comment: ""), id: transactionID)

        ClashProxy.cleanCache()

        let reloadCallback: (ErrorString?) -> Void = { [weak self] err in
            guard let self = self,
                  self.activeConfigUpdateID == transactionID else { return }
            guard EnhancedModeLifecyclePolicy.finishConfigUpdateShouldApply(
                transactionID: transactionID,
                activeTransactionID: self.activeConfigUpdateID,
                isTerminating: self.isTerminating
            ), lifecycleGeneration == self.enhancedModeGeneration else {
                self.finishConfigUpdate(
                    transactionID: transactionID,
                    error: "Config update cancelled: lifecycle changed"
                )
                return
            }
            if let err {
                if let validatedBaselineID {
                    self.restoreVerifiedRuntimeBaselineIfAvailable(scope: reloadRuntimeScope, receiptID: validatedBaselineID)
                }
                Logger.log("[Runtime Configuration] stage=reload_failed transaction=\(transactionID) reason=\(RuntimeConfigApplyDiagnostics.sanitize(err))", level: .error)
                self.clearRuntimeTransitionStatus(id: transactionID)
                if showError { UpdateConfigAction.showError(text: err, configName: config) }
                MenuItemFactory.recreateProxyMenuItems()
                self.finishConfigUpdate(transactionID: transactionID, error: err)
                return
            }
            if let selectedConfig { ConfigManager.selectConfigName = selectedConfig }
            self.finishReloadAfterConfigReadback(transactionID: transactionID, showNotification: showNotification)
        }

        requestConfigUpdateApplyingRuntimePatch(configName: config,
                                                portHandoffDeadline: portHandoffDeadline, handoffIsCurrent: handoffIsCurrent,
                                                baselineState: { validatedBaselineID = $0 }, progressID: transactionID,
                                                callback: reloadCallback)
    }

    private func finishReloadAfterConfigReadback(transactionID: UUID, showNotification: Bool) {
        let readback = ManagedOperationSettlement<Bool> { [weak self] verified in
            guard let self, self.activeConfigUpdateID == transactionID,
                  !self.isTerminating, !self.isRestarting else { return }
            if verified, self.automaticRecoverySelections == nil, self.automaticRecoveryNeedsRetry {
                self.automaticRecoveryNeedsRetry = false
                self.enhancedModeMenuItem.state = ConfigManager.shared.isEnhancedModeActive ? .on : .off
            }
            self.resetStreamApi()
            self.runAfterConfigReload?()
            self.runAfterConfigReload = nil
            if showNotification, verified {
                NSUserNotificationCenter.default.post(
                    title: NSLocalizedString("Reload Config Succeed", comment: ""),
                    info: NSLocalizedString("Success", comment: "")
                )
            }
            MenuItemFactory.recreateProxyMenuItems(coreReloaded: true)
            NotificationCenter.default.post(name: .reloadDashboard, object: nil)
            self.finishConfigUpdate(transactionID: transactionID,
                                    error: verified ? nil : "Config reloaded, but its current settings could not be verified.")
        }
        readback.scheduleTimeout(after: 12, outcome: { false })
        syncConfig { _ = readback.finish(true) }
    }

    func applyProxyBypassSettings() {
        if ConfigManager.shared.proxyPortAutoSet {
            SystemProxyManager.shared.enableProxy()
        }

        guard !Settings.enhancedMode, ConfigManager.shared.isRunning else {
            return
        }
        scheduleProxyBypassConfigReload()
    }

    private func scheduleProxyBypassConfigReload(after delay: TimeInterval = 0.15) {
        pendingProxyBypassReloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingProxyBypassReloadWork = nil
            guard !Settings.enhancedMode, ConfigManager.shared.isRunning else {
                return
            }
            guard !self.isConfigUpdating else {
                self.scheduleProxyBypassConfigReload(after: 0.3)
                return
            }
            self.updateConfig(showNotification: false) { error in
                if let error {
                    Logger.log(
                        "Failed to apply updated System Proxy bypass rules: \(error)",
                        level: .warning
                    )
                } else {
                    Logger.log("Applied updated System Proxy bypass rules")
                }
            }
        }
        pendingProxyBypassReloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func requestConfigUpdateApplyingRuntimePatch(configName: String,
                                                         portHandoffDeadline: TimeInterval? = nil,
                                                         handoffIsCurrent: (() -> Bool)? = nil,
                                                         baselineState: ((UUID?) -> Void)? = nil, progressID: UUID? = nil,
                                                         callback: @escaping ((ErrorString?) -> Void)) {
        let generation = proxySelectionGeneration
        var selectedConfig = ConfigManager.selectConfigName
        let scope = runtimeConfigurationScope
        let context = ApiRequest.runtimeConfigContext()
        let remoteID = RemoteControlManager.selectConfig?.uuid
        let lockChange = claudeLockChange
        let lockSettings = lockChange?.runtimeSettings
        let enhanced = ConfigManager.shared.isEnhancedModeActive
        let custom = Settings.enhancedModeUseCustomConfig
        let mtu = Settings.tunMTU
        let device = Settings.tunInterfaceName
        let bypass = Settings.bypassChineseApps
        let fallbackPort = Int(Settings.proxyPort)
        let mode = lockSettings?.mode ?? desiredOutboundMode ?? ConfigManager.selectOutBoundMode
        let isCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.ownsRuntimeControl && !self.isTerminating && !self.isRestarting &&
                (handoffIsCurrent?() ?? true) &&
                self.proxySelectionGeneration == generation && ConfigManager.selectConfigName == selectedConfig &&
                self.runtimeConfigurationScope == scope && ApiRequest.runtimeConfigContext() == context &&
                RemoteControlManager.selectConfig?.uuid == remoteID &&
                (lockChange == nil || self.isCurrentClaudeLockChange(lockChange!))
        }
        let callbackGate = EnhancedModeCompletionGate()
        let finish: (ErrorString?) -> Void = { error in
            guard callbackGate.claim() else { return }
            DispatchQueue.main.async { callback(isCurrent() ? error : "Config update cancelled: core/API scope changed.") }
        }
        baselineState?(nil)
        ensureConfirmedRuntimeBaseline(scope: scope, context: context, isCurrent: isCurrent) { baselineError in
            guard isCurrent(), baselineError == nil else { finish(baselineError ?? "Runtime scope changed"); return }
            baselineState?(self.runtimeConfigTransactions.confirmed?.id)
            let confirmed = self.confirmedRuntimeRoot(scope: scope)
            let plan = confirmed.flatMap {
                RuntimeConfigReadbackPolicy.portPlan(config: $0,
                                                     apiPort: Int(ConfigManager.shared.apiPort) ?? 0, owned: true)
            }
            if enhanced && plan == nil { finish("The enhanced core has no verified port plan"); return }
            let planJSON = plan.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let apiAddress = confirmed?["external-controller"] as? String
                ?? "127.0.0.1:\(ConfigManager.shared.apiPort)"
            ConfigManager.getConfigPath(configName: configName) { sourcePath in
                guard isCurrent() else { finish("Config update scope changed"); return }
                let id = UUID().uuidString
                let runtimePath = kConfigFolderPath + ".runtime_config.\(id).yaml"
                let enhancedPath = kConfigFolderPath + ".enhanced_config.\(id).yaml"
                let cleanup = {
                    try? FileManager.default.removeItem(atPath: runtimePath)
                    try? FileManager.default.removeItem(atPath: enhancedPath)
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let patch = self.writeRuntimePatchedConfigIfNeeded(for: configName, sourcePath: sourcePath,
                                                                           includeRulePatch: !enhanced, outputPath: runtimePath, lockSettings: lockSettings)
                        if let error = patch.error { throw NSError(domain: "ClashFX.RuntimeConfig", code: 1,
                                                                   userInfo: [NSLocalizedDescriptionKey: error]) }
                        let text = try String(contentsOfFile: patch.path ?? sourcePath, encoding: .utf8)
                        guard var root = try Yams.load(yaml: text) as? [String: Any] else {
                            throw NSError(domain: "ClashFX.RuntimeConfig", code: 2)
                        }
                        root = RuntimeConfigReadbackPolicy.preservingImplicitPorts(in: root,
                                                                                   confirmed: confirmed, fallback: fallbackPort)
                        root["mode"] = mode.rawValue
                        root["external-controller"] = apiAddress
                        root["secret"] = context.secret
                        try Yams.dump(object: root).write(toFile: runtimePath, atomically: true, encoding: .utf8)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runtimePath)
                        var candidatePath = runtimePath
                        if enhanced {
                            if custom {
                                guard (root["tun"] as? [String: Any])?["enable"] as? Bool == true,
                                      (root["dns"] as? [String: Any])?["enable"] as? Bool == true else {
                                    throw NSError(domain: "ClashFX.RuntimeConfig", code: 3,
                                                  userInfo: [NSLocalizedDescriptionKey: "Custom enhanced reload must keep TUN and DNS enabled"])
                                }
                                try Self.retargetEnhancedDNSConfig(at: runtimePath, port: (plan?["dnsPort"] as? Int) ?? 0)
                            } else {
                                let generated = clashWriteEnhancedConfigWithPorts(runtimePath.goStringBuffer(),
                                                                                  enhancedPath.goStringBuffer(), self.mergedTunRouteExcludeList(patch.routeExcludeEntries).goStringBuffer(),
                                                                                  GoUint32(mtu), device.goStringBuffer(), bypass ? 1 : 0, planJSON.goStringBuffer())?.toString()
                                guard let generated, !generated.hasPrefix("error:") else {
                                    throw NSError(domain: "ClashFX.RuntimeConfig", code: 4,
                                                  userInfo: [NSLocalizedDescriptionKey: generated ?? "Could not prepare the confirmed listener plan"])
                                }
                                candidatePath = enhancedPath
                            }
                        }
                        DispatchQueue.main.async {
                            guard isCurrent() else { cleanup(); finish("Config update scope changed"); return }
                            self.applyRuntimeConfiguration(path: candidatePath, profile: configName, isCurrent: isCurrent,
                                                           portHandoffDeadline: portHandoffDeadline, baselineState: baselineState,
                                                           progressID: progressID,
                                                           onVerifiedRollbackProfile: { selectedConfig = $0 }) { error in
                                cleanup()
                                finish(error)
                            }
                        }
                    } catch {
                        cleanup()
                        DispatchQueue.main.async { finish(error.localizedDescription) }
                    }
                }
            }
        }
    }

    private var runtimeConfigurationScope: String {
        let core = ConfigManager.shared.isEnhancedModeActive
            ? "enhanced:\(activeEnhancedModeLaunchID?.uuidString ?? "unknown")"
            : "builtin:\(runtimeCoreSessionID.uuidString)"
        let context = ApiRequest.runtimeConfigContext()
        return core + ":" + context.apiURL + ":" + String(context.direct)
    }

    private var configSyncReadbackIdentity: RuntimeConfigReadbackPolicy.SyncIdentity {
        let context = ApiRequest.runtimeConfigContext()
        return RuntimeConfigReadbackPolicy.SyncIdentity(
            runtimeScope: runtimeConfigurationScope,
            apiURL: context.apiURL,
            directAPI: context.direct,
            secret: context.secret,
            selectedConfig: ConfigManager.selectConfigName,
            coreUpdateEpoch: ApiRequest.currentRuntimeConfigReadbackEpoch(),
            configurationGeneration: runtimeConfigTransactions.readbackGeneration
        )
    }

    private func confirmedRuntimeRoot(scope: String) -> [String: Any]? {
        guard let receipt = runtimeConfigTransactions.confirmed, receipt.scope == scope,
              let text = String(data: receipt.data, encoding: .utf8) else { return nil }
        return (try? Yams.load(yaml: text)) as? [String: Any]
    }

    private func validateRuntimeCandidate(file: URL, isCurrent: @escaping () -> Bool,
                                          completion: @escaping (String?) -> Void) {
        guard isCurrent(), let binary = Bundle.main.url(forResource: "mihomo_core", withExtension: nil) else {
            completion("Runtime validation cancelled or its validator is unavailable"); return
        }
        let id = UUID()
        let enhanced = ConfigManager.shared.isEnhancedModeActive
        DispatchQueue.global(qos: .userInitiated).async {
            if enhanced {
                guard let text = try? String(contentsOf: file, encoding: .utf8),
                      let root = (try? Yams.load(yaml: text)) as? [String: Any],
                      let dns = root["dns"] as? [String: Any], let listen = dns["listen"] as? String,
                      EnhancedDNSProbeTargetPolicy.host(from: listen) != nil else {
                    DispatchQueue.main.async { completion("The configured DNS listener has no supported probe address") }
                    return
                }
            }
            let endpointError = clashValidateRuntimeConfig(file.path.goStringBuffer())?.toString()
            DispatchQueue.main.async {
                guard isCurrent() else { completion("Runtime validation scope changed"); return }
                guard endpointError == "" else {
                    if let endpointError = endpointError { Self.logPortConflictOwner(endpointError) }
                    completion(endpointError?.hasPrefix("error:[port_conflict]") == true
                        ? endpointError : "Runtime configuration structure or endpoints are invalid")
                    return
                }
                let runner = RuntimeConfigValidationRunner(binary: binary,
                                                           resourceDirectory: URL(fileURLWithPath: kConfigFolderPath), timeout: 10)
                self.runtimeValidationOperations[id] = runner.validate(file: file) { error in
                    self.runtimeValidationOperations[id] = nil
                    completion(isCurrent() ? error : "Runtime validation scope changed")
                }
            }
        }
    }

    private func verifyRuntimeCandidate(file: URL, context: ApiRequest.RuntimeConfigContext,
                                        isCurrent: @escaping () -> Bool,
                                        readback: (([String: Any]) -> Void)? = nil,
                                        completion: @escaping (RuntimeConfigTransactionController.VerificationResult) -> Void) {
        guard isCurrent(), let text = try? String(contentsOf: file, encoding: .utf8),
              let root = (try? Yams.load(yaml: text)) as? [String: Any] else {
            completion(.failed("Runtime candidate scope or snapshot is unavailable")); return
        }
        ApiRequest.readRuntimeConfig(context: context) { actual, error in
            guard isCurrent(), let actual else {
                completion(.failed(error ?? "Core configuration readback is unavailable")); return
            }
            if let error = RuntimeConfigReadbackPolicy.readbackError(expected: root, actual: actual) {
                completion(.failed(error)); return
            }
            readback?(actual)
            let finish: () -> Void = {
                guard isCurrent() else { completion(.failed("Runtime scope changed during verification")); return }
                ApiRequest.probeRuntimeConfigDataPlane(context: context,
                                                       authenticationRequired: !(root["authentication"] as? [String] ?? []).isEmpty,
                                                       completion: completion)
            }
            guard ConfigManager.shared.isEnhancedModeActive,
                  let launchID = self.activeEnhancedModeLaunchID,
                  let launchPath = self.activeEnhancedModeConfigPath else { finish(); return }
            let dns = root["dns"] as? [String: Any]
            let dnsPort = self.listenPort(from: dns?["listen"] as? String)
            guard let dnsHost = EnhancedDNSProbeTargetPolicy.host(from: dns?["listen"] as? String ?? "") else {
                completion(.failed("The configured DNS listener has no supported probe address")); return
            }
            let probeContext = EnhancedModeLaunchContext(generation: self.enhancedModeGeneration,
                                                         launchID: launchID, apiPort: ConfigManager.shared.apiPort, secret: context.secret,
                                                         dnsPort: dnsPort,
                                                         dnsHost: dnsHost,
                                                         proxyPorts: Self.readProxyPorts(from: root), configPath: launchPath,
                                                         deadline: Date().addingTimeInterval(4))
            let device = (actual["tun"] as? [String: Any])?["device"] as? String
            let readinessHelper = self.captureCoreReadinessHelper()
            DispatchQueue.global(qos: .userInitiated).async {
                let owned = self.currentCoreOwnsExpectedListeners(probeContext, using: readinessHelper) == .ready
                let protocolReady = owned && self.expectedEnhancedDNSPortResponses(dnsPort, host: probeContext.dnsHost) != nil
                let tunReady = self.hasUsableEnhancedTunInterface(expectedDevice: device)
                DispatchQueue.main.async {
                    guard isCurrent() else { completion(.failed("Runtime scope changed during listener verification")); return }
                    guard protocolReady, tunReady else {
                        completion(.failed("Core listener ownership, TUN interface or DNS UDP/TCP verification failed")); return
                    }
                    finish()
                }
            }
        }
    }

    private func confirmEnhancedRuntimeConfiguration(at path: String, completion: @escaping (String?) -> Void) {
        let scope = runtimeConfigurationScope
        let context = ApiRequest.runtimeConfigContext()
        let profile = enhancedPreparationProfileName
        let current: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.ownsRuntimeControl && !self.isTerminating && self.runtimeConfigurationScope == scope &&
                ConfigManager.shared.isEnhancedModeActive && context == ApiRequest.runtimeConfigContext()
        }
        verifyRuntimeCandidate(file: URL(fileURLWithPath: path), context: context, isCurrent: current) { result in
            guard current() else { completion("Enhanced checkpoint scope changed"); return }
            guard case let .verified(dataPlane) = result else {
                if case let .failed(error) = result { completion(error) }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let data = try? Data(contentsOf: URL(fileURLWithPath: path))
                DispatchQueue.main.async {
                    guard current(), let data else { completion("Enhanced checkpoint snapshot is unavailable"); return }
                    self.runtimeConfigTransactions.adoptConfirmed(data: data, scope: scope, dataPlane: dataPlane, isCurrent: current) { result in
                        switch result {
                        case let .success(receipt):
                            self.lastConfirmedEnhancedData = receipt.data
                            self.lastConfirmedEnhancedAPIPort = Int(ConfigManager.shared.apiPort)
                            self.saveConfirmedEnhancedPortPreference()
                            self.confirmedRuntimeProfileName = profile
                            self.isCoreConfigSnapshotVerified = true
                            Logger.log("Enhanced configuration checkpoint confirmed; data plane=\(dataPlane)")
                            completion(nil)
                        case .failure: completion("Could not save the enhanced configuration checkpoint")
                        }
                    }
                }
            }
        }
    }

    private func saveConfirmedEnhancedPortPreference() {
        guard let root = confirmedRuntimeRoot(scope: runtimeConfigurationScope),
              let plan = RuntimeConfigReadbackPolicy.portPlan(config: root,
                                                              apiPort: lastConfirmedEnhancedAPIPort ?? 0, owned: false) else { return }
        UserDefaults.standard.set(plan, forKey: "ClashFX.ConfirmedEnhancedPorts")
    }

    private func captureBuiltInRecoveryCheckpoint() {
        // A suspended or failed core cannot provide a newer trusted snapshot.
        // Keep the last frozen graph across retries instead of recapturing its
        // bootstrap metadata (or erasing it after failed readback).
        guard ConfigManager.shared.isRunning, !ConfigManager.shared.isEnhancedModeActive else {
            Logger.log("[Runtime Checkpoint] stage=capture outcome=retained reason=no_live_builtin_core")
            return
        }
        let receipt = runtimeConfigTransactions.confirmed.flatMap { $0.scope == runtimeConfigurationScope ? $0 : nil }
        // A checked resume restores the frozen graph before a new transaction
        // receipt exists. Reuse that graph, not an arbitrary submitted config,
        // when preserving its already-verified profile identity.
        let verifiedRecovery = confirmedRuntimeProfileName != nil && confirmedRuntimeProfileName == builtInRecoveryProfileName
            ? builtInRecoveryCheckpoint : nil
        let capturedProfile = receipt != nil || verifiedRecovery != nil ? confirmedRuntimeProfileName : nil
        guard !runtimeConfigTransactions.isBusy, !runtimeConfigTransactions.isUncertain,
              let data = receipt?.data ?? verifiedRecovery ?? clashGetLastSubmittedConfig()?.toString().data(using: .utf8),
              let text = String(data: data, encoding: .utf8),
              let root = (try? Yams.load(yaml: text)) as? [String: Any],
              let current = clashGetConfigs()?.toString().data(using: .utf8),
              let actual = (try? JSONSerialization.jsonObject(with: current)) as? [String: Any],
              let refreshed = RuntimeConfigReadbackPolicy.refreshedConfirmedRoot(root, actual: actual),
              let frozen = try? Yams.dump(object: refreshed) else {
            builtInRecoveryCheckpoint = nil; builtInRecoveryProfileName = nil; return
        }
        builtInRecoveryCheckpoint = Data(frozen.utf8)
        // A bootstrap seed alone is never evidence that a profile was applied.
        builtInRecoveryProfileName = capturedProfile
    }

    private func ensureConfirmedRuntimeBaseline(scope: String, context: ApiRequest.RuntimeConfigContext,
                                                isCurrent: @escaping () -> Bool,
                                                completion: @escaping (String?) -> Void) {
        guard !runtimeConfigTransactions.isUncertain else {
            completion("Previous configuration apply is unconfirmed; restart the core before another configuration switch"); return
        }
        let previous = runtimeConfigTransactions.confirmed.flatMap { $0.scope == scope ? $0 : nil }
        guard previous != nil || !ConfigManager.shared.isEnhancedModeActive else {
            completion("The enhanced core has no confirmed configuration checkpoint"); return
        }
        let seed = ManagedOperationSettlement<String?> { error in
            DispatchQueue.main.async { completion(error) }
        }
        seed.scheduleTimeout(after: 12, queue: .main) { "Runtime baseline confirmation timed out" }
        let fresh: () -> Bool = { !seed.isSettled && isCurrent() }
        let inspect: (Data?) -> Void = { data in
            guard fresh(), let data, let text = String(data: data, encoding: .utf8),
                  let root = (try? Yams.load(yaml: text)) as? [String: Any] else {
                _ = seed.finish("No immutable configuration baseline is available from this core session"); return
            }
            ApiRequest.readRuntimeConfig(context: context) { actual, error in
                guard fresh() else { _ = seed.finish("Runtime baseline scope changed"); return }
                guard let actual else {
                    _ = seed.finish(error ?? "Core configuration readback was unavailable"); return
                }
                guard let refreshed = RuntimeConfigReadbackPolicy.refreshedConfirmedRoot(root, actual: actual) else {
                    Logger.log("[Runtime Checkpoint] stage=readback_comparison result=mismatch", level: .warning)
                    _ = seed.finish("The running core no longer matches its confirmed listener checkpoint"); return
                }
                guard let text = try? Yams.dump(object: refreshed) else {
                    Logger.log("[Runtime Checkpoint] stage=yaml_encoding result=failed", level: .error)
                    _ = seed.finish("Could not serialize the confirmed runtime configuration checkpoint"); return
                }
                self.runtimeConfigTransactions.adoptConfirmed(data: Data(text.utf8), scope: scope, isCurrent: fresh) { result in
                    switch result {
                    case .success: _ = seed.finish(nil)
                    case .failure: _ = seed.finish("The confirmed configuration checkpoint could not be saved")
                    }
                }
            }
        }
        if let previous { inspect(previous.data) }
        else { ApiRequest.lastSubmittedRuntimeConfig(completion: inspect) }
    }

    private func applyRuntimeConfiguration(path: String, profile: String, isCurrent: @escaping () -> Bool,
                                           portHandoffDeadline: TimeInterval? = nil,
                                           baselineState: ((UUID?) -> Void)? = nil,
                                           progressID: UUID? = nil,
                                           onVerifiedRollbackProfile: ((String) -> Void)? = nil,
                                           completion: @escaping (String?) -> Void) {
        let scope = runtimeConfigurationScope
        let context = ApiRequest.runtimeConfigContext()
        let current: () -> Bool = { [weak self] in
            guard let self else { return false }
            return isCurrent() && self.ownsRuntimeControl && !self.isTerminating && !self.isRestarting &&
                self.runtimeConfigurationScope == scope && context == ApiRequest.runtimeConfigContext()
        }
        baselineState?(nil)
        ensureConfirmedRuntimeBaseline(scope: scope, context: context, isCurrent: current) { error in
            guard current(), error == nil else { completion(error ?? "Runtime scope changed"); return }
            baselineState?(self.runtimeConfigTransactions.confirmed?.id)
            ApiRequest.readRuntimeProxySelections(context: context) { previousSelections, selectionError in
                guard current(), let previousSelections else { completion(selectionError ?? "Current manual proxy selections could not be confirmed"); return }
                let confirmedRoot = self.confirmedRuntimeRoot(scope: scope)
                let baselineID = self.runtimeConfigTransactions.confirmed?.id
                let mode = self.claudeLockChange?.runtimeSettings.mode ?? self.desiredOutboundMode ?? ConfigManager.selectOutBoundMode
                let apiAddress = (confirmedRoot?["external-controller"] as? String)
                    ?? "127.0.0.1:\(ConfigManager.shared.apiPort)"
                let fallback = Int(Settings.proxyPort)
                DispatchQueue.global(qos: .userInitiated).async {
                    let result: Result<(Data, [String: Any]), Error> = Result {
                        let text = try String(contentsOfFile: path, encoding: .utf8)
                        guard var root = try Yams.load(yaml: text) as? [String: Any] else {
                            throw NSError(domain: "ClashFX.RuntimeConfig", code: 1)
                        }
                        root = RuntimeConfigReadbackPolicy.preservingImplicitPorts(in: root, confirmed: confirmedRoot, fallback: fallback)
                        root["mode"] = mode.rawValue
                        root["external-controller"] = apiAddress
                        root["secret"] = context.secret
                        if let error = RuntimeConfigReadbackPolicy.candidateError(root) {
                            throw NSError(domain: "ClashFX.RuntimeConfig", code: 5, userInfo: [NSLocalizedDescriptionKey: error])
                        }
                        // The built-in bridge applies the session's IPv6 setting.
                        if context.direct {
                            root = RuntimeConfigReadbackPolicy.preservingBuiltInSessionIPv6(in: root, confirmed: confirmedRoot)
                        }
                        return (try Data(Yams.dump(object: root).utf8), root)
                    }
                    let submit: (String?) -> Void = { waitError in
                        guard current() else { completion("Runtime scope changed while preparing configuration"); return }
                        if let waitError { completion(waitError); return }
                        guard case let .success((data, _)) = result else { completion("The candidate runtime configuration could not be prepared"); return }
                        let previousProfile = self.confirmedRuntimeProfileName
                        let baselineKind = RuntimeConfigBaselineKind(confirmedProfile: previousProfile)
                        Logger.log("[Runtime Configuration] stage=submit baseline_kind=\(baselineKind.rawValue) transport=\(context.direct ? "embedded" : "http")")
                        let previousFile = self.runtimeConfigTransactions.confirmed?.file
                        let previousReceiptID = self.runtimeConfigTransactions.confirmed?.id
                        var desiredSelections = [String: String]()
                        for record in ConfigManager.selectedProxyRecords where record.config == profile {
                            desiredSelections[record.group] = record.selected
                        }
                        var verifiedReadbacks = [String: [String: Any]]()
                        let publish: (RuntimeConfigTransactionController.Receipt) -> Void = { receipt in
                            guard let actual = verifiedReadbacks[receipt.file.path],
                                  let bytes = try? JSONSerialization.data(withJSONObject: actual),
                                  let config = ClashConfig.fromData(bytes) else { return }
                            ConfigManager.shared.currentConfig = config
                        }
                        let client = RuntimeConfigTransactionController.Client(
                            validate: { file, done in self.validateRuntimeCandidate(file: file, isCurrent: current, completion: done) },
                            apply: { file, done in
                                guard current() else { done(.uncertain("Runtime scope changed before configuration apply")); return }
                                ApiRequest.applyRuntimeConfig(file: file, context: context) { result in
                                    guard current() else { done(.uncertain("Runtime scope changed during configuration apply")); return }
                                    guard case .accepted = result else { done(result); return }
                                    let restoring = file == previousFile
                                    ApiRequest.restoreRuntimeProxySelections(records: restoring ? previousSelections : desiredSelections,
                                                                             strict: restoring, context: context, isCurrent: current, completion: done)
                                }
                            },
                            verify: { file, done in
                                self.verifyRuntimeCandidate(file: file, context: context, isCurrent: current,
                                                            readback: { verifiedReadbacks[file.path] = $0 }, completion: done)
                            }
                        )
                        self.runtimeConfigTransactions.submit(data: data, scope: scope, isCurrent: current, client: client,
                            retryAfterVerifiedRollback: baselineKind == .startup,
                            onRetry: { reason in
                                Logger.log("[Runtime Configuration] stage=retry attempt=2 baseline_kind=startup rollback=verified reason=\(RuntimeConfigApplyDiagnostics.sanitize(reason))", level: .warning)
                            }) { outcome in
                            switch outcome {
                            case let .applied(receipt):
                                publish(receipt)
                                self.confirmedRuntimeProfileName = profile
                                self.startupConfigurationFailure = nil
                                if ConfigManager.shared.isEnhancedModeActive {
                                    self.lastConfirmedEnhancedData = receipt.data
                                    self.lastConfirmedEnhancedAPIPort = Int(ConfigManager.shared.apiPort)
                                    self.saveConfirmedEnhancedPortPreference()
                                }
                                self.isCoreConfigSnapshotVerified = true
                                Logger.log("[Runtime Configuration] stage=verified baseline_kind=profile receipt=\(receipt.id) data_plane=\(receipt.dataPlane)")
                                completion(nil)
                            case let .rolledBack(receipt, reason):
                                guard current() else { completion("Configuration transaction was cancelled"); return }
                                publish(receipt)
                                if let previousProfile {
                                    // Only this verified rollback may change the expected
                                    // selection before the outer completion scope check.
                                    onVerifiedRollbackProfile?(previousProfile)
                                    ConfigManager.selectConfigName = previousProfile
                                }
                                self.isCoreConfigSnapshotVerified = true
                                self.syncConfig()
                                Logger.log("[Runtime Configuration] stage=rollback_verified baseline_kind=\(baselineKind.rawValue) receipt=\(receipt.id)", level: .warning)
                                completion(baselineKind.rollbackMessage(reason: reason))
                            case let .rejected(reason):
                                if current(), let previousReceiptID {
                                    self.restoreVerifiedRuntimeBaselineIfAvailable(scope: scope, receiptID: previousReceiptID)
                                }
                                completion(reason)
                            case let .unknown(reason):
                                ApiRequest.cancelRuntimeConfigOperations()
                                self.isCoreConfigSnapshotVerified = false
                                completion("Configuration state is unknown; no new settings were committed. \(reason)")
                            case .cancelled: completion("Configuration transaction was cancelled")
                            }
                        }
                    }
                    DispatchQueue.main.async {
                        guard let portHandoffDeadline, case let .success((_, candidate)) = result else {
                            submit(nil)
                            return
                        }
                        let baselineIsCurrent: () -> Bool = {
                            current() && self.runtimeConfigTransactions.confirmed?.id == baselineID
                        }
                        self.waitForBuiltInProfilePorts(in: candidate, baseline: confirmedRoot, deadline: portHandoffDeadline,
                                                        isCurrent: baselineIsCurrent, progressID: progressID, completion: submit)
                    }
                }
            }
        }
    }

    private func restoreVerifiedRuntimeBaselineIfAvailable(scope: String, receiptID: UUID) {
        guard RuntimeConfigReadbackPolicy.baselineMatchesReadback(
            confirmedID: runtimeConfigTransactions.confirmed?.id, validatedID: receiptID
        ), RuntimeConfigReadbackPolicy.canRestoreVerifiedBaseline(
            scopeMatches: ownsRuntimeControl && !isTerminating && !isRestarting && runtimeConfigurationScope == scope,
            hasConfirmedBaseline: confirmedRuntimeRoot(scope: scope) != nil,
            transactionBusy: runtimeConfigTransactions.isBusy,
            transactionUncertain: runtimeConfigTransactions.isUncertain
        ), let root = confirmedRuntimeRoot(scope: scope),
        let metadata = RuntimeConfigReadbackPolicy.confirmedBasicMetadata(root),
        let bytes = try? JSONSerialization.data(withJSONObject: metadata),
        let baseline = ClashConfig.fromData(bytes) else { return }
        ConfigManager.shared.currentConfig = baseline
        isCoreConfigSnapshotVerified = true
    }

    private struct RuntimeConfigPatch {
        var path: String?
        var routeExcludeEntries: [String] = []
        var error: String?
    }

    private var isNodeHostnameDNSPromptPending = false

    /// The subscription resolves proxy node host names with its own DNS. Ask
    /// once per distinct value before replacing it; "keep" is remembered too.
    private func promptNodeHostnameDNSConfirmation(fingerprint: String, subscriptionValue: [String]) {
        guard fingerprint != Settings.nodeHostnameDNSDeclinedFingerprint else {
            Logger.log("[Node DNS] subscription resolver kept (previously declined)", level: .debug)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isNodeHostnameDNSPromptPending, !self.isTerminating,
                  fingerprint != Settings.nodeHostnameDNSDeclinedFingerprint else { return }
            self.isNodeHostnameDNSPromptPending = true
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = NSLocalizedString("Resolve Proxy Node Host Names with Public DNS?", comment: "")
            alert.informativeText = String(
                format: NSLocalizedString(
                    "This subscription sets its own resolver for proxy node host names:\n%@\n\nReplace it with public DNS (%@)? If that resolver returns empty answers, every node stops connecting.",
                    comment: ""
                ),
                subscriptionValue.joined(separator: ", "),
                NodeHostnameDNSPolicy.publicResolvers.joined(separator: ", ")
            )
            alert.addButton(withTitle: NSLocalizedString("Use Public DNS", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Keep Subscription DNS", comment: ""))
            let response = alert.runModal()
            self.isNodeHostnameDNSPromptPending = false
            if response == .alertFirstButtonReturn {
                Settings.nodeHostnameDNSConfirmedFingerprint = fingerprint
                Logger.log("[Node DNS] user confirmed replacing the subscription's proxy-server-nameserver")
                // The prompt usually appears while a reload is in flight; updateConfig
                // queues the request in that case instead of dropping it.
                self.updateConfig(showNotification: false, showError: false)
            } else {
                Settings.nodeHostnameDNSDeclinedFingerprint = fingerprint
                Logger.log("[Node DNS] user kept the subscription's proxy-server-nameserver")
            }
        }
    }

    private func writeRuntimePatchedConfigIfNeeded(
        for configName: String,
        sourcePath: String,
        includeRulePatch: Bool,
        outputPath: String? = nil,
        lockSettings: ClaudeLockRuntimeSettings? = nil
    ) -> RuntimeConfigPatch {
        let lockEnabled = lockSettings?.enabled ?? Settings.claudeProxyLockEnabled
        let lockTarget = lockSettings?.target ?? Settings.claudeProxyLockTarget
        let requiresValidConfig = lockEnabled || lockSettings != nil
        let targetPath = outputPath ?? Self.runtimePatchedConfigPath
        let removePatched: () -> Void = {
            try? FileManager.default.removeItem(atPath: targetPath)
        }

        guard FileManager.default.fileExists(atPath: sourcePath) else {
            removePatched()
            return RuntimeConfigPatch(error: requiresValidConfig ? "The active configuration could not be read." : nil)
        }

        do {
            let yaml = try String(contentsOfFile: sourcePath, encoding: .utf8)
            guard var root = try Yams.load(yaml: yaml) as? [String: Any] else {
                Logger.log("[Runtime Patch] YAML root is not a dictionary, skipping", level: .warning)
                removePatched()
                return RuntimeConfigPatch(error: requiresValidConfig ? "The active configuration is not a YAML dictionary." : nil)
            }

            var changed = applyProfileRuleDirectives(in: &root)
            changed = applyProfileMixin(to: &root) || changed

            let nodeDNSDecision = NodeHostnameDNSPolicy.apply(
                to: &root,
                profileID: configName,
                enabled: Settings.nodeHostnameDNSOverrideEnabled,
                confirmedFingerprint: Settings.nodeHostnameDNSConfirmedFingerprint
            )
            switch nodeDNSDecision {
            case .applied:
                changed = true
                Logger.log("[Node DNS] proxy-server-nameserver set to public resolvers for '\(configName)'")
            case let .needsConfirmation(fingerprint, subscriptionValue):
                // Candidate/validation patches (explicit output path) must not prompt.
                if outputPath == nil {
                    promptNodeHostnameDNSConfirmation(fingerprint: fingerprint, subscriptionValue: subscriptionValue)
                }
            case .alreadyApplied, .notApplicable:
                break
            }

            let measurementMethod = Settings.benchmarkMeasurementMethod
            changed = RuntimeBenchmarkSettingsPolicy.apply(
                measurementMethod,
                to: &root
            ) || changed

            if lockEnabled {
                if ClaudeProxyLockPolicy.isValidTarget(lockTarget) {
                    let target = lockTarget
                    let providers = claudeLockProviderSnapshots(in: root)
                    let outcome = ClaudeProxyLockPolicy.apply(
                        to: &root,
                        target: target,
                        providers: providers
                    )
                    guard outcome.applied else {
                        removePatched()
                        return RuntimeConfigPatch(error: outcome.rejectionReason ?? "The locked proxy has an unsafe dialer dependency.")
                    }
                    changed = outcome.applied || changed
                    logClaudeProxyLockOutcome(outcome, target: target)
                } else {
                    removePatched()
                    return RuntimeConfigPatch(error: "The Claude Proxy Lock target is invalid.")
                }
            }

            if includeRulePatch && !(lockSettings?.enhanced ?? Settings.enhancedMode) {
                let injectedRules = Settings.proxyIgnoreListAsRules()
                if !injectedRules.isEmpty {
                    let existingRules: [String]
                    if let rules = root["rules"] {
                        guard let parsedRules = rules as? [String] else {
                            Logger.log("[Runtime Patch] YAML rules is not a string array, skipping", level: .warning)
                            removePatched()
                            return RuntimeConfigPatch(error: requiresValidConfig ? "The active configuration has invalid rules." : nil)
                        }
                        existingRules = parsedRules
                    } else {
                        existingRules = []
                    }
                    root["rules"] = injectedRules + existingRules
                    changed = true
                }
            }

            guard changed else {
                removePatched()
                return RuntimeConfigPatch()
            }

            let patched = try Yams.dump(object: root)
            try patched.write(toFile: targetPath, atomically: true, encoding: .utf8)
            Logger.log("[Runtime Patch] Wrote runtime config for \(configName) to \(targetPath)")
            return RuntimeConfigPatch(path: targetPath)
        } catch {
            Logger.log("[Runtime Patch] Failed: \(error.localizedDescription)", level: .warning)
            removePatched()
            return RuntimeConfigPatch(error: requiresValidConfig ? "Could not prepare the runtime configuration: \(error.localizedDescription)" : nil)
        }
    }

    private func logClaudeProxyLockOutcome(
        _ outcome: ClaudeProxyLockPolicy.ApplyOutcome,
        target: String
    ) {
        if let dropped = outcome.droppedDialerProxy {
            Logger.log(
                "[Claude Proxy Lock] \(target) pointed its dialer at \"\(dropped)\", which this profile does not define; ignoring it",
                level: .warning
            )
        }
        if let relay = outcome.relayProxy {
            Logger.log("[Claude Proxy Lock] \(target) exits on the locked node; its server is reached through \(relay)")
        } else {
            Logger.log(
                "[Claude Proxy Lock] \(target) has no fast relay, so its server is dialed directly",
                level: .warning
            )
        }
    }

    private func claudeLockProviderSnapshots(in root: [String: Any]) -> [ClaudeProxyLockPolicy.ProviderSnapshot] {
        guard let providers = root["proxy-providers"] as? [String: Any] else { return [] }
        return providers.keys.sorted().compactMap { name in
            guard let provider = providers[name] as? [String: Any] else { return nil }
            var proxies = proxyDictionaries(from: provider["payload"])
            if let path = provider["path"] as? String {
                let fullPath = resolvedClaudeProviderPath(path)
                if let yaml = try? String(contentsOfFile: fullPath, encoding: .utf8),
                   let fileRoot = try? Yams.load(yaml: yaml) as? [String: Any] {
                    proxies.append(contentsOf: proxyDictionaries(from: fileRoot["proxies"]))
                }
            }
            let override = provider["override"] as? [String: Any]
            return ClaudeProxyLockPolicy.ProviderSnapshot(
                name: name,
                dialerProxy: provider["dialer-proxy"] as? String,
                overrideDialerProxy: override?["dialer-proxy"] as? String,
                proxies: proxies
            )
        }
    }

    private func proxyDictionaries(from value: Any?) -> [[String: Any]] {
        if let proxies = value as? [[String: Any]] {
            return proxies
        }
        if let proxies = value as? [Any] {
            return proxies.compactMap { $0 as? [String: Any] }
        }
        return []
    }

    private func resolvedClaudeProviderPath(_ path: String) -> String {
        if path.hasPrefix("/") {
            return path
        }
        let relative = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
        return (kConfigFolderPath as NSString).appendingPathComponent(relative)
    }

    private func mergedTunRouteExcludeList(_ extras: [String]) -> String {
        var seen = Set<String>()
        var merged: [String] = []
        for entry in Settings.normalizeAndPersistTunRouteExcludeList() + extras {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            merged.append(trimmed)
        }
        return merged.joined(separator: ",")
    }

    private func applyProfileMixin(to root: inout [String: Any]) -> Bool {
        guard FileManager.default.fileExists(atPath: Paths.profileMixinPath) else { return false }

        do {
            let yaml = try String(contentsOfFile: Paths.profileMixinPath, encoding: .utf8)
            guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            guard var mixin = try Yams.load(yaml: yaml) as? [String: Any] else {
                Logger.log("[Profile Mixin] YAML root is not a dictionary, skipping", level: .warning)
                return false
            }
            applyProfileRuleDirectives(from: &mixin, to: &root)
            root = mergeProfileMixin(mixin, into: root)
            Logger.log("[Profile Mixin] Applied \(Paths.profileMixinPath)")
            return true
        } catch {
            Logger.log("[Profile Mixin] Failed: \(error.localizedDescription)", level: .warning)
            return false
        }
    }

    private func applyProfileRuleDirectives(in root: inout [String: Any]) -> Bool {
        guard let ruleDirectives = takeProfileRuleDirectives(from: &root) else { return false }

        logProfileProcessRuleWarningIfNeeded(ruleDirectives.prepend + ruleDirectives.append)
        let existingRules = profileMixinRules(from: root["rules"])
        root["rules"] = mergeUniqueRules(ruleDirectives.prepend + existingRules + ruleDirectives.append)
        return true
    }

    private func applyProfileRuleDirectives(from mixin: inout [String: Any], to root: inout [String: Any]) {
        guard let ruleDirectives = takeProfileRuleDirectives(from: &mixin) else { return }

        logProfileProcessRuleWarningIfNeeded(ruleDirectives.prepend + ruleDirectives.append)
        let existingRules = profileMixinRules(from: root["rules"])
        root["rules"] = mergeUniqueRules(ruleDirectives.prepend + existingRules + ruleDirectives.append)
    }

    private func takeProfileRuleDirectives(from root: inout [String: Any]) -> (prepend: [String], append: [String])? {
        guard var profile = root["profile"] as? [String: Any] else { return nil }

        let prependRules = profileMixinRules(from: profile.removeValue(forKey: "prepend-rules"))
        let appendRules = profileMixinRules(from: profile.removeValue(forKey: "append-rules"))
        guard !prependRules.isEmpty || !appendRules.isEmpty else { return nil }

        if profile.isEmpty {
            root["profile"] = nil
        } else {
            root["profile"] = profile
        }

        return (prependRules, appendRules)
    }

    private func logProfileProcessRuleWarningIfNeeded(_ rules: [String]) {
        guard !Settings.enhancedMode else { return }
        let hasProcessRule = rules.contains { rule in
            rule.hasPrefix("PROCESS-NAME,") || rule.hasPrefix("PROCESS-PATH,")
        }
        if hasProcessRule {
            Logger.log("[Profile Rules] PROCESS-NAME and PROCESS-PATH rules require Enhanced Mode (TUN) to match reliably", level: .warning)
        }
    }

    private func profileMixinRules(from value: Any?) -> [String] {
        guard let value = value else { return [] }
        if let rules = value as? [String] {
            return rules
        }
        if let rules = value as? [Any] {
            return rules.compactMap { $0 as? String }
        }
        Logger.log("[Profile Mixin] Rule directive is not a string array, skipping", level: .warning)
        return []
    }

    private func mergeUniqueRules(_ rules: [String]) -> [String] {
        var seen = Set<String>()
        return rules.filter { rule in
            guard !seen.contains(rule) else { return false }
            seen.insert(rule)
            return true
        }
    }

    private func mergeProfileMixin(_ mixin: [String: Any], into base: [String: Any]) -> [String: Any] {
        var merged = base
        for (key, mixinValue) in mixin {
            if let baseDict = merged[key] as? [String: Any], let mixinDict = mixinValue as? [String: Any] {
                merged[key] = mergeProfileMixin(mixinDict, into: baseDict)
            } else if let baseArray = merged[key] as? [[String: Any]], let mixinArray = mixinValue as? [[String: Any]] {
                merged[key] = mergeNamedArray(baseArray, with: mixinArray)
            } else if let baseArray = merged[key] as? [String], let mixinArray = mixinValue as? [String] {
                merged[key] = baseArray + mixinArray.filter { !baseArray.contains($0) }
            } else {
                merged[key] = mixinValue
            }
        }
        return merged
    }

    private func mergeNamedArray(_ base: [[String: Any]], with mixin: [[String: Any]]) -> [[String: Any]] {
        var merged = base
        for item in mixin {
            if let name = item["name"] as? String,
               let index = merged.firstIndex(where: { ($0["name"] as? String) == name }) {
                merged[index] = mergeProfileMixin(item, into: merged[index])
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    /// Going back to sleep invalidates any recovery still in flight: its pending
    /// steps (DNS flush, reload, notification) belong to a wake that is over.
    /// Bumping the generation makes every queued or in-flight step abandon.
    @objc func abandonWakeRecoveryOnSleep() {
        guard !isTerminating else { return }
        pendingWakeRecoveryWork?.cancel()
        pendingWakeRecoveryWork = nil
        wakeRecoveryGeneration += 1
        proxyPathWatchdogPolicy.reset()
        Logger.log("[Proxy Path] system going to sleep; abandoning wake recovery (generation \(wakeRecoveryGeneration))", level: .warning)
    }

    @objc func resetProxySettingOnWakeupFromSleep() {
        guard !isTerminating else { return }
        Logger.log("Wake recovery: didWake received")
        recordWakeRecoveryBreadcrumb("didWake received", expectsProgressWithin: Self.wakeRecoveryDelay + 2)

        if !ApiRequest.useDirectApi() {
            resetStreamApi()
        }

        if ConfigManager.shared.proxyPortAutoSet,
           !ConfigManager.shared.proxyShouldPaused.value,
           !ConfigManager.shared.isProxySetByOtherVariable.value || Settings.claudeProxyLockEnabled {
            wakeSystemProxyRecoveryRequested = true
            requestSystemProxyAutoRecovery()
        }

        scheduleWakeRecovery()
    }

    private func scheduleWakeRecovery() {
        guard !isTerminating else { return }
        pendingWakeRecoveryWork?.cancel()
        wakeRecoveryGeneration += 1
        let generation = wakeRecoveryGeneration
        recordWakeRecoveryBreadcrumb(
            "generation \(generation) scheduled",
            expectsProgressWithin: Self.wakeRecoveryDelay + 2
        )
        let work = DispatchWorkItem { [weak self] in
            self?.recoverProxyAfterWake(
                generation: generation,
                attemptsLeft: Self.wakeRecoveryMaxAttempts
            )
        }
        pendingWakeRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeRecoveryDelay, execute: work)
    }

    /// Mid-session node-hostname resolution faults (an upstream DoH server that
    /// starts answering with empty results) leave every node unusable while the
    /// core and the DIRECT data plane look healthy. The wake ladder never runs
    /// then, so probe the selected nodes on a timer and hand a node-resolution
    /// verdict to the same ladder, rate limited by `ProxyPathWatchdogPolicy`.
    private func startProxyPathWatchdog() {
        proxyPathWatchdogTimer?.invalidate()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.proxyPathWatchdogInterval,
            repeats: true
        ) { [weak self] _ in
            self?.runProxyPathWatchdogTick()
        }
        timer.tolerance = 15
        proxyPathWatchdogTimer = timer
    }

    private func runProxyPathWatchdogTick() {
        guard Settings.nodeResolutionWatchdogEnabled else {
            proxyPathWatchdogPolicy.reset()
            return
        }
        guard ownsRuntimeControl,
              ConfigManager.shared.isRunning,
              !isTerminating,
              !isRestarting,
              !isConfigUpdating,
              !isWakeEnhancedModeRestarting,
              !isEnhancedModeRuntimeRecoveryPending,
              !isProxyPathWatchdogProbing else { return }
        isProxyPathWatchdogProbing = true
        let generation = wakeRecoveryGeneration
        proxyPathSampler.sample(configName: ConfigManager.selectConfigName) { [weak self] verdict, samples in
            guard let self = self else { return }
            self.isProxyPathWatchdogProbing = false
            guard generation == self.wakeRecoveryGeneration, !self.isTerminating else { return }
            if case .failing = verdict {
                let detail = samples.map { "\(BenchmarkProbeDiagnostic.safeNodeLabel($0.leaf))=\($0.failure.map { "\($0)" } ?? "ok")" }
                Logger.log("[Proxy Path] watchdog verdict \(verdict): \(detail.joined(separator: ", "))", level: .warning)
            }
            guard self.proxyPathWatchdogPolicy.shouldEscalate(verdict: verdict, now: Date()) else { return }
            Logger.log("[Proxy Path] watchdog escalating node-resolution fault to recovery ladder", level: .warning)
            self.runProxyPathRecovery(ProxyPathRecoveryLadder(generation: generation))
        }
    }

    private func startEnhancedModeHealthMonitor() {
        enhancedModeHealthTimer?.invalidate()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.enhancedModeHealthInterval,
            repeats: true
        ) { [weak self] _ in
            self?.checkEnhancedModeRuntimeHealth()
        }
        timer.tolerance = 3
        enhancedModeHealthTimer = timer
    }

    private func checkEnhancedModeRuntimeHealth() {
        guard Settings.enhancedMode,
              ConfigManager.shared.isEnhancedModeActive,
              enhancedModeMenuItem.isEnabled else {
            coreCPUWatchdogPolicy.reset()
            coreCPUWatchdogSummary = Settings.enhancedMode
                ? "enabled preference; runtime not active"
                : "inactive"
            consecutiveEnhancedModeHealthFailures = 0
            consecutiveEnhancedModeAPIFailures = 0
            enhancedModeAPIFailureStartedAt = nil
            consecutiveEnhancedModeDataPlaneFailures = 0
            enhancedModeRuntimeHealthSummary = Settings.enhancedMode
                ? "enabled preference; runtime not active"
                : "inactive"
            return
        }
        guard !isWakeEnhancedModeRestarting,
              !isEnhancedModeRuntimeRecoveryPending else { return }
        guard Date() >= enhancedModeHealthGraceUntil else {
            coreCPUWatchdogPolicy.reset()
            coreCPUWatchdogSummary = "startup grace period"
            consecutiveEnhancedModeHealthFailures = 0
            consecutiveEnhancedModeAPIFailures = 0
            enhancedModeAPIFailureStartedAt = nil
            consecutiveEnhancedModeDataPlaneFailures = 0
            return
        }
        checkEnhancedModeCoreCPU()
        guard !isEnhancedModeHealthCheckInFlight else { return }

        isEnhancedModeHealthCheckInFlight = true
        checkCoreHealthAfterWake { [weak self] health in
            guard let self = self else { return }

            guard Settings.enhancedMode,
                  ConfigManager.shared.isEnhancedModeActive,
                  self.enhancedModeMenuItem.isEnabled,
                  !self.isWakeEnhancedModeRestarting,
                  !self.isEnhancedModeRuntimeRecoveryPending else {
                self.isEnhancedModeHealthCheckInFlight = false
                self.consecutiveEnhancedModeHealthFailures = 0
                self.consecutiveEnhancedModeDataPlaneFailures = 0
                return
            }

            switch health {
            case .healthy:
                if self.consecutiveEnhancedModeHealthFailures > 0 {
                    Logger.log("Enhanced Mode runtime health recovered")
                    self.enhancedModeRuntimeHealthSummary =
                        "control plane recovered; awaiting data-plane probe"
                }
                self.consecutiveEnhancedModeHealthFailures = 0
                self.consecutiveEnhancedModeAPIFailures = 0
                self.enhancedModeAPIFailureStartedAt = nil
                self.checkEnhancedModeDataPlaneIfDue()
            case let .unhealthy(reason):
                if NetworkChangeNotifier.getPrimaryInterface() == nil {
                    self.isEnhancedModeHealthCheckInFlight = false
                    self.enhancedModeRuntimeHealthSummary = "waiting for a physical network interface"
                    Logger.log("Enhanced Mode health probe deferred while no primary interface is available", level: .warning)
                    return
                }
                let failureKind: EnhancedModeRuntimeFailureKind =
                    reason.localizedCaseInsensitiveContains("interface")
                        ? .tunInterfaceUnavailable
                        : (reason.localizedCaseInsensitiveContains("TUN")
                            ? .tunDisabled
                            : .apiUnavailable)
                let now = Date()
                let trafficIsFlowing = self.enhancedModeTrafficIsFlowing()
                let apiFailureDuration: TimeInterval
                if failureKind == .apiUnavailable {
                    if self.enhancedModeAPIFailureStartedAt == nil {
                        self.enhancedModeAPIFailureStartedAt = now
                    }
                    self.consecutiveEnhancedModeAPIFailures += 1
                    apiFailureDuration = max(
                        0,
                        now.timeIntervalSince(self.enhancedModeAPIFailureStartedAt ?? now)
                    )
                } else {
                    self.consecutiveEnhancedModeAPIFailures = 0
                    self.enhancedModeAPIFailureStartedAt = nil
                    apiFailureDuration = 0
                }
                if !EnhancedModeRuntimeRecoveryPolicy.shouldRecover(
                    from: failureKind,
                    trafficIsFlowing: trafficIsFlowing,
                    sustainedAPIFailureCount: self.consecutiveEnhancedModeAPIFailures,
                    sustainedAPIFailureDuration: apiFailureDuration,
                    apiFailureAttemptLimit: Self.enhancedModeAPIActiveTrafficFailureLimit,
                    apiFailureDeadline: Self.enhancedModeAPIActiveTrafficFailureDeadline
                ) {
                    self.isEnhancedModeHealthCheckInFlight = false
                    self.enhancedModeRuntimeHealthSummary =
                        "control plane reported \(reason); traffic still flowing; " +
                        "failure \(self.consecutiveEnhancedModeAPIFailures)/" +
                        "\(Self.enhancedModeAPIActiveTrafficFailureLimit)"
                    Logger.log(
                        "Enhanced Mode transient API health failure (\(reason)) while traffic is still flowing; deferring rebuild",
                        level: .warning
                    )
                    return
                }
                if failureKind == .apiUnavailable, trafficIsFlowing {
                    self.isEnhancedModeHealthCheckInFlight = false
                    self.consecutiveEnhancedModeHealthFailures = 0
                    self.consecutiveEnhancedModeDataPlaneFailures = 0
                    self.enhancedModeRuntimeHealthSummary =
                        "API failed \(self.consecutiveEnhancedModeAPIFailures) times over " +
                        "\(Int(apiFailureDuration))s while traffic continued; rebuilding core"
                    let failureCount = self.consecutiveEnhancedModeAPIFailures
                    self.consecutiveEnhancedModeAPIFailures = 0
                    self.enhancedModeAPIFailureStartedAt = nil
                    self.captureAndRestartEnhancedMode(
                        reason: "control plane API stayed unavailable for " +
                            "\(failureCount) checks / \(Int(apiFailureDuration))s while traffic continued: \(reason)"
                    )
                    return
                }
                self.isEnhancedModeHealthCheckInFlight = false
                self.consecutiveEnhancedModeDataPlaneFailures = 0
                self.consecutiveEnhancedModeHealthFailures += 1
                let failures = self.consecutiveEnhancedModeHealthFailures
                self.enhancedModeRuntimeHealthSummary =
                    "control-plane failed \(failures)/" +
                    "\(Self.enhancedModeHealthFailureThreshold): \(reason)"
                guard failures >= Self.enhancedModeHealthFailureThreshold else {
                    Logger.log(
                        "Enhanced Mode runtime health failed: \(reason) " +
                            "(\(failures)/\(Self.enhancedModeHealthFailureThreshold))",
                        level: .warning
                    )
                    return
                }

                self.consecutiveEnhancedModeHealthFailures = 0
                Logger.log(
                    "Enhanced Mode runtime is unhealthy: \(reason); rebuilding core",
                    level: .error
                )
                self.captureAndRestartEnhancedMode(
                    reason: "control plane unhealthy after " +
                        "\(Self.enhancedModeHealthFailureThreshold) checks: \(reason)"
                )
            }
        }
    }

    private func checkEnhancedModeCoreCPU() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isCoreCPUStatusCheckInFlight else { return }
        guard !isSpeedTesting, !isConfigUpdating else {
            coreCPUWatchdogPolicy.reset()
            coreCPUWatchdogSummary = "paused during benchmark or configuration update"
            return
        }
        let trafficAge = Date().timeIntervalSince(latestTrafficUpdateTime)
        guard trafficAge < 0 ||
            trafficAge > Self.coreCPUActiveTrafficFreshness ||
            latestTrafficBytesPerSecond < Self.coreCPUActiveTrafficThreshold else {
            coreCPUWatchdogPolicy.reset()
            coreCPUWatchdogSummary =
                "paused during active traffic: \(latestTrafficBytesPerSecond) B/s"
            return
        }
        guard let helper = PrivilegedHelperManager.shared.helper() else {
            coreCPUWatchdogPolicy.reset()
            coreCPUWatchdogSummary = "helper unavailable"
            return
        }

        isCoreCPUStatusCheckInFlight = true
        coreCPUStatusRequestGeneration += 1
        let requestGeneration = coreCPUStatusRequestGeneration
        let invocation: Void? = helper.getMihomoCoreStatus? { [weak self] optionalStatus in
            DispatchQueue.main.async {
                guard let self = self,
                      requestGeneration == self.coreCPUStatusRequestGeneration else { return }
                self.isCoreCPUStatusCheckInFlight = false
                guard Settings.enhancedMode,
                      ConfigManager.shared.isEnhancedModeActive,
                      self.enhancedModeMenuItem.isEnabled,
                      !self.isWakeEnhancedModeRestarting,
                      !self.isEnhancedModeRuntimeRecoveryPending else {
                    self.coreCPUWatchdogPolicy.reset()
                    return
                }

                let status = optionalStatus ?? [:]
                guard (status["running"] as? NSNumber)?.boolValue == true,
                      let launchID = status["launchID"] as? String,
                      let processIdentifier = (status["pid"] as? NSNumber)?.intValue,
                      let cpuTimeNanoseconds = (status["cpuTimeNanoseconds"] as? NSNumber)?.doubleValue,
                      let sampleUptime = (status["sampleUptime"] as? NSNumber)?.doubleValue else {
                    self.coreCPUWatchdogPolicy.reset()
                    self.coreCPUWatchdogSummary = status["cpuSampleError"] as? String
                        ?? "CPU telemetry unavailable"
                    return
                }

                let sample = CoreCPUWatchdogSample(
                    launchID: launchID,
                    processIdentifier: processIdentifier,
                    cpuTime: cpuTimeNanoseconds / 1_000_000_000,
                    sampleUptime: sampleUptime
                )
                self.handleCoreCPUWatchdogDecision(
                    self.coreCPUWatchdogPolicy.observe(sample),
                    sample: sample
                )
            }
        }
        if invocation == nil {
            coreCPUStatusRequestGeneration += 1
            isCoreCPUStatusCheckInFlight = false
            coreCPUWatchdogPolicy.reset()
            coreCPUWatchdogSummary = "installed helper lacks CPU telemetry"
            return
        }

        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.enhancedModeHelperRequestTimeout
        ) { [weak self] in
            guard let self = self,
                  self.isCoreCPUStatusCheckInFlight,
                  requestGeneration == self.coreCPUStatusRequestGeneration else { return }
            self.coreCPUStatusRequestGeneration += 1
            self.isCoreCPUStatusCheckInFlight = false
            self.coreCPUWatchdogPolicy.reset()
            self.coreCPUWatchdogSummary = "helper CPU telemetry timed out"
            Logger.log(
                "Enhanced Mode core CPU telemetry timed out",
                level: .warning
            )
        }
    }

    private func handleCoreCPUWatchdogDecision(
        _ decision: CoreCPUWatchdogDecision,
        sample: CoreCPUWatchdogSample
    ) {
        dispatchPrecondition(condition: .onQueue(.main))

        func percentage(_ utilization: Double) -> Int {
            Int((utilization * 100).rounded())
        }

        switch decision {
        case .invalid:
            coreCPUWatchdogSummary = "invalid CPU telemetry"
        case .baseline:
            coreCPUWatchdogSummary = "baseline pid=\(sample.processIdentifier)"
        case let .normal(utilization):
            coreCPUWatchdogSummary = "normal: \(percentage(utilization))% of one core"
        case let .elevated(utilization, consecutiveSamples):
            coreCPUWatchdogSummary =
                "elevated: \(percentage(utilization))% of one core " +
                "for \(consecutiveSamples) sample(s)"
            if consecutiveSamples == 1 {
                Logger.log(
                    "Enhanced Mode core CPU is elevated: \(coreCPUWatchdogSummary)",
                    level: .warning
                )
            }
        case let .captureDiagnostic(utilization, consecutiveSamples):
            coreCPUWatchdogSummary =
                "diagnostic capture: \(percentage(utilization))% of one core " +
                "for \(consecutiveSamples) sample(s)"
            Logger.log(
                "Enhanced Mode core CPU remained elevated; capturing diagnostic: " +
                    coreCPUWatchdogSummary,
                level: .error
            )
            captureExternalCoreDiagnostic(reason: coreCPUWatchdogSummary) {}
        case let .recover(utilization, consecutiveSamples):
            let reason =
                "sustained core CPU: \(percentage(utilization))% of one core " +
                "for \(consecutiveSamples) sample(s), pid=\(sample.processIdentifier), " +
                "launch=\(sample.launchID)"
            let now = Date()
            guard now.timeIntervalSince(lastCoreCPURecoveryTime) >=
                Self.coreCPURecoveryCooldown else {
                coreCPUWatchdogSummary = "recovery cooldown active after \(reason)"
                Logger.log(
                    "Enhanced Mode core CPU remains elevated, but automatic recovery " +
                        "is in cooldown: \(reason)",
                    level: .warning
                )
                return
            }

            lastCoreCPURecoveryTime = now
            coreCPUWatchdogSummary = "automatic recovery triggered: \(reason)"
            Logger.log(
                "Enhanced Mode core CPU remained elevated; rebuilding core: \(reason)",
                level: .error
            )
            captureAndRestartEnhancedMode(reason: reason)
        }
    }

    private func checkEnhancedModeDataPlaneIfDue() {
        let now = Date()
        guard now.timeIntervalSince(lastEnhancedModeDataPlaneProbeAt) >=
            Self.enhancedModeDataPlaneProbeInterval,
            !isSpeedTesting,
            !isConfigUpdating,
            NetworkChangeNotifier.getPrimaryInterface() != nil else {
            isEnhancedModeHealthCheckInFlight = false
            return
        }

        lastEnhancedModeDataPlaneProbeAt = now
        probeEnhancedModeDataPlane { [weak self] result in
            guard let self = self else { return }
            self.isEnhancedModeHealthCheckInFlight = false

            guard Settings.enhancedMode,
                  ConfigManager.shared.isEnhancedModeActive,
                  self.enhancedModeMenuItem.isEnabled,
                  !self.isWakeEnhancedModeRestarting,
                  !self.isEnhancedModeRuntimeRecoveryPending else {
                self.consecutiveEnhancedModeDataPlaneFailures = 0
                return
            }

            self.handleEnhancedModeDataPlaneHealth(result)
        }
    }

    private func probeEnhancedModeDataPlane(
        completion: @escaping (EnhancedModeDataPlaneHealth) -> Void
    ) {
        probeEnhancedModeDataPlane(
            context: EnhancedModeDataPlaneProbeContext(
                urls: Self.enhancedModeDataPlaneProbeURLs,
                index: 0,
                coreFailureReasons: [],
                directFailureReasons: []
            )
        ) { [weak self] outboundHealth in
            guard let self = self else { return }
            guard case let .healthy(delay) = outboundHealth else {
                completion(outboundHealth)
                return
            }
            self.probeCoreDNS { healthy, reason in
                completion(
                    healthy
                        ? .healthy(delay: delay)
                        : .coreUnavailable(reason)
                )
            }
        }
    }

    private func probeEnhancedModeDataPlane(
        context: EnhancedModeDataPlaneProbeContext,
        completion: @escaping (EnhancedModeDataPlaneHealth) -> Void
    ) {
        guard context.index < context.urls.count else {
            completion(.networkUnavailable(
                coreReason: context.coreFailureReasons.joined(separator: "; "),
                directReason: context.directFailureReasons.joined(separator: "; ")
            ))
            return
        }

        let probeURL = context.urls[context.index]
        probeCoreDirectDataPlane(url: probeURL) { [weak self] delay, coreReason in
            guard let self = self else { return }
            if let delay {
                completion(.healthy(delay: delay))
                return
            }

            self.probeSystemDirectBaseline(url: probeURL) {
                directReachable, directReason in
                if directReachable {
                    completion(.coreUnavailable(
                        "endpoint \(context.index + 1): \(coreReason)"
                    ))
                } else {
                    var nextContext = context
                    nextContext.coreFailureReasons.append(
                        "endpoint \(context.index + 1): \(coreReason)"
                    )
                    nextContext.directFailureReasons.append(
                        "endpoint \(context.index + 1): \(directReason)"
                    )
                    nextContext.index += 1
                    self.probeEnhancedModeDataPlane(
                        context: nextContext,
                        completion: completion
                    )
                }
            }
        }
    }

    private func probeCoreDirectDataPlane(
        url probeURL: String,
        completion: @escaping (_ delay: Int?, _ reason: String) -> Void
    ) {
        guard var components = URLComponents(
            string: ConfigManager.apiUrl.appending("/proxies/DIRECT/delay")
        ) else {
            completion(nil, "invalid DIRECT probe URL")
            return
        }
        components.queryItems = [
            URLQueryItem(
                name: "timeout",
                value: "\(Self.enhancedModeDataPlaneProbeTimeoutMilliseconds)"
            ),
            URLQueryItem(name: "url", value: probeURL)
        ]
        guard let url = components.url else {
            completion(nil, "invalid DIRECT probe query")
            return
        }

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: Self.enhancedModeDataPlaneProbeRequestTimeout
        )
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        for header in ApiRequest.authHeader() {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }

        enhancedModeHealthURLSession.dataTask(with: request) { data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let delay: Int? = {
                guard (200 ..< 300).contains(statusCode),
                      let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let value = root["delay"] as? NSNumber,
                      value.intValue > 0 else {
                    return nil
                }
                return value.intValue
            }()
            let reason: String
            if delay != nil {
                reason = ""
            } else if let error {
                reason = "DIRECT probe error=\(error.localizedDescription)"
            } else {
                reason = "DIRECT probe status=\(statusCode) returned no delay"
            }
            DispatchQueue.main.async {
                completion(delay, reason)
            }
        }.resume()
    }

    private func probeSystemDirectBaseline(
        url probeURL: String,
        completion: @escaping (_ reachable: Bool, _ reason: String) -> Void
    ) {
        guard let url = URL(string: probeURL) else {
            completion(false, "invalid direct baseline URL")
            return
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: Self.enhancedModeDataPlaneProbeRequestTimeout
        )
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        enhancedModeHealthURLSession.dataTask(with: request) { _, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let reachable = response is HTTPURLResponse
            let reason: String
            if reachable {
                reason = "status=\(statusCode)"
            } else {
                reason = error?.localizedDescription ?? "no HTTP response"
            }
            DispatchQueue.main.async {
                completion(reachable, reason)
            }
        }.resume()
    }

    /// Attributes a port conflict to the process holding the port, whether it
    /// arrives as a classified `[port_conflict]` or as a raw bind failure from a
    /// core start. Diagnostics only; nothing is signalled or modified.
    private static func logPortConflictOwner(_ error: String) {
        let ports = Array(PortConflictParser.ports(in: error).prefix(4))
        guard !ports.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for port in ports {
                let result = PortOwnerProbe.owners(ofLocalPort: port)
                Logger.log("Port conflict on \(port): \(result.summary)", level: .warning)
            }
            // The owner of a root-run core is not inspectable here, but whether
            // the listener is still present, and for how long, is.
            PortListenProbe.sample(ports: ports) { Logger.log("Port conflict \($0)", level: .warning) }
        }
    }

    private func probeCoreDNS(
        completion: @escaping (_ healthy: Bool, _ reason: String) -> Void
    ) {
        guard var components = URLComponents(
            string: ConfigManager.apiUrl.appending("/dns/query")
        ) else {
            completion(false, "invalid DNS probe URL")
            return
        }
        components.queryItems = [
            URLQueryItem(name: "name", value: Self.enhancedModeDNSProbeName),
            URLQueryItem(name: "type", value: "A")
        ]
        guard let url = components.url else {
            completion(false, "invalid DNS probe query")
            return
        }

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: Self.enhancedModeDataPlaneProbeRequestTimeout
        )
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        for header in ApiRequest.authHeader() {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }

        enhancedModeHealthURLSession.dataTask(with: request) { data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let dnsHealthy: Bool = {
                guard (200 ..< 300).contains(statusCode),
                      let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (root["Status"] as? NSNumber)?.intValue == 0,
                      let answers = root["Answer"] as? [Any],
                      !answers.isEmpty else {
                    return false
                }
                return true
            }()
            let reason: String
            if dnsHealthy {
                reason = ""
            } else if let error {
                reason = "core DNS probe error=\(error.localizedDescription)"
            } else {
                reason = "core DNS probe status=\(statusCode) returned no answer"
            }
            DispatchQueue.main.async {
                completion(dnsHealthy, reason)
            }
        }.resume()
    }

    private func handleEnhancedModeDataPlaneHealth(_ health: EnhancedModeDataPlaneHealth) {
        switch health {
        case let .healthy(delay):
            if consecutiveEnhancedModeDataPlaneFailures > 0 {
                Logger.log(
                    "Enhanced Mode data plane recovered (DIRECT \(delay) ms)"
                )
            }
            consecutiveEnhancedModeDataPlaneFailures = RuntimeDataPlaneFailurePolicy.nextFailureCount(
                current: consecutiveEnhancedModeDataPlaneFailures,
                outcome: .healthy
            )
            enhancedModeRuntimeHealthSummary = "healthy (DIRECT \(delay) ms)"

        case let .networkUnavailable(coreReason, directReason):
            let preservedFailures = RuntimeDataPlaneFailurePolicy.nextFailureCount(
                current: consecutiveEnhancedModeDataPlaneFailures,
                outcome: .baselineUnavailable
            )
            if preservedFailures > 0 {
                Logger.log(
                    "Enhanced Mode data-plane result is inconclusive because the " +
                        "system direct baseline also failed; preserving prior failure evidence",
                    level: .warning
                )
            }
            consecutiveEnhancedModeDataPlaneFailures = preservedFailures
            enhancedModeRuntimeHealthSummary =
                "inconclusive (system direct baseline unavailable)"
            Logger.log(
                "Enhanced Mode data-plane probe inconclusive: core=\(coreReason); " +
                    "system-direct=\(directReason)",
                level: .warning
            )

        case let .coreUnavailable(reason):
            consecutiveEnhancedModeDataPlaneFailures = RuntimeDataPlaneFailurePolicy.nextFailureCount(
                current: consecutiveEnhancedModeDataPlaneFailures,
                outcome: .confirmedCoreFailure
            )
            let failures = consecutiveEnhancedModeDataPlaneFailures
            enhancedModeRuntimeHealthSummary =
                "failed \(failures)/\(Self.enhancedModeDataPlaneFailureThreshold) " +
                "(system direct baseline healthy)"

            guard failures >= Self.enhancedModeDataPlaneFailureThreshold else {
                Logger.log(
                    "Enhanced Mode data-plane probe failed while system direct is " +
                        "reachable: \(reason) " +
                        "(\(failures)/\(Self.enhancedModeDataPlaneFailureThreshold))",
                    level: .warning
                )
                return
            }

            consecutiveEnhancedModeDataPlaneFailures = 0
            let now = Date()
            guard now.timeIntervalSince(lastEnhancedModeDataPlaneRecoveryTime) >=
                Self.enhancedModeDataPlaneRecoveryCooldown else {
                enhancedModeRuntimeHealthSummary =
                    "failure threshold reached; recovery cooldown active"
                Logger.log(
                    "Enhanced Mode data plane remains unhealthy, but automatic " +
                        "recovery is in cooldown",
                    level: .warning
                )
                return
            }

            lastEnhancedModeDataPlaneRecoveryTime = now
            enhancedModeRuntimeHealthSummary =
                "automatic recovery triggered after confirmed data-plane failures"
            let diagnosticReason =
                "runtime data plane failed \(Self.enhancedModeDataPlaneFailureThreshold) " +
                "times while system direct remained reachable: \(reason)"
            captureAndRestartEnhancedMode(reason: diagnosticReason)
        }
    }

    private func captureAndRestartEnhancedMode(reason: String) {
        guard claudeLockChange == nil else { return }
        guard Settings.enhancedMode || ConfigManager.shared.isEnhancedModeActive,
              !enhancedModeLifecycle.isTransitionInProgress,
              !isWakeEnhancedModeRestarting,
              !isEnhancedModeRuntimeRecoveryPending, deferredAutomaticRecoveryID == nil else {
            return
        }

        if deferAutomaticRecoveryForModeQueue({ [weak self] in
            self?.captureAndRestartEnhancedMode(reason: reason)
        }) { return }

        let now = Date()
        guard now.timeIntervalSince(lastEnhancedModeRuntimeRecoveryTime) >=
            Self.enhancedModeRuntimeRecoveryCooldown else {
            enhancedModeRuntimeHealthSummary = "automatic recovery cooldown active"
            Logger.log(
                "Enhanced Mode recovery skipped during cooldown",
                level: .warning
            )
            return
        }

        lastEnhancedModeRuntimeRecoveryTime = now
        automaticRecoveryTrigger = reason.hasPrefix("sustained core CPU:") ? "cpu-watchdog"
            : (reason.hasPrefix("runtime data plane failed") ? "data-plane" : "runtime-health")
        Logger.log("[Automatic Recovery] stage=request trigger=\(automaticRecoveryTrigger) generation=\(enhancedModeGeneration)", level: .warning)
        isEnhancedModeRuntimeRecoveryPending = true
        let generation = enhancedModeGeneration
        enhancedModeRuntimeHealthSummary =
            "automatic recovery pending after confirmed runtime failure"
        logEnhancedModeRuntimeDiagnosticSnapshot(reason: reason)
        captureExternalCoreDiagnostic(reason: reason) { [weak self] in
            guard let self = self else { return }
            guard generation == self.enhancedModeGeneration, !self.isTerminating else { return }
            self.isEnhancedModeRuntimeRecoveryPending = false
            guard Settings.enhancedMode || ConfigManager.shared.isEnhancedModeActive,
                  !self.enhancedModeLifecycle.isTransitionInProgress,
                  !self.isWakeEnhancedModeRestarting else {
                return
            }
            Logger.log(
                "Enhanced Mode runtime is unhealthy after confirmed checks; " +
                    "rebuilding core",
                level: .error
            )
            self.restartEnhancedModeAfterWake(
                attemptsLeft: Self.wakeEnhancedModeRestartMaxAttempts
            )
        }
    }

    private func logEnhancedModeRuntimeDiagnosticSnapshot(reason: String) {
        let config = ConfigManager.shared.currentConfig
        Logger.log(
            "Enhanced Mode runtime diagnostic: reason=\(reason); " +
                "primaryInterface=\(NetworkChangeNotifier.getPrimaryInterface() ?? "none"); " +
                "systemProxyMatches=\(NetworkChangeNotifier.isCurrentSystemSetToClash()); " +
                "httpPort=\(config?.usedHttpPort ?? 0); " +
                "apiPort=\(ConfigManager.shared.apiPort); " +
                "tun=\(tunInterfaceSummaryForLog())",
            level: .error
        )
    }

    private func recoverFromCoreLogFailure(_ reason: CoreLogRecoveryReason) {
        let recover = { [weak self] in
            guard let self = self else { return }
            guard !self.isTerminating else { return }
            guard Settings.enhancedMode,
                  ConfigManager.shared.isEnhancedModeActive,
                  self.enhancedModeMenuItem.isEnabled,
                  !self.isWakeEnhancedModeRestarting,
                  !self.isEnhancedModeRuntimeRecoveryPending else {
                return
            }
            let now = Date()
            guard now.timeIntervalSince(self.lastCoreLogRecoveryTime) >=
                Self.fatalTunRecoveryCooldown else { return }

            self.lastCoreLogRecoveryTime = now
            if reason == .outboundInterfaceUnavailable,
               NetworkChangeNotifier.getPrimaryInterface() == nil {
                self.enhancedModeRuntimeHealthSummary = "waiting for a physical network interface"
                Logger.log("Enhanced Mode recovery deferred: no primary network interface", level: .warning)
                return
            }
            self.consecutiveEnhancedModeHealthFailures = 0
            let message: String
            switch reason {
            case .closedTunSocket:
                message = "Detected a closed TUN socket read loop; rebuilding Enhanced Mode"
            case .outboundInterfaceUnavailable:
                message = "Detected a TUN outbound-interface error storm; rebuilding Enhanced Mode"
            }
            Logger.log(message, level: .error)
            self.captureAndRestartEnhancedMode(
                reason: "fatal core log signal: \(message)"
            )
        }

        if Thread.isMainThread {
            recover()
        } else {
            DispatchQueue.main.async(execute: recover)
        }
    }

    private func recoverProxyAfterWake(generation: Int, attemptsLeft: Int) {
        guard claudeLockChange == nil else { return }
        guard generation == wakeRecoveryGeneration else {
            Logger.log(
                "Wake recovery: ignored obsolete generation \(generation)",
                level: .debug
            )
            return
        }
        recordWakeRecoveryBreadcrumb(
            "generation \(generation) probing with \(attemptsLeft) attempt(s) left",
            expectsProgressWithin: Self.enhancedModeHealthRequestTimeout + 2
        )
        guard !isWakeEnhancedModeRestarting else {
            Logger.log("Wake recovery: Enhanced Mode rebuild already in progress", level: .debug)
            recordWakeRecoveryBreadcrumb(
                "generation \(generation) deferred to Enhanced Mode rebuild"
            )
            return
        }

        guard NetworkChangeNotifier.getPrimaryInterface() != nil else {
            guard attemptsLeft > 1 else {
                Logger.log("Wake recovery: primary interface never became ready", level: .error)
                recordWakeRecoveryBreadcrumb(
                    "generation \(generation) ended: primary interface unavailable"
                )
                return
            }
            Logger.log("Wake recovery: waiting for primary interface (\(attemptsLeft - 1) retries left)", level: .warning)
            let retryDelay = WakeRecoveryRetryPolicy.delay(
                baseDelay: Self.wakeRecoveryRetryDelay,
                maximumAttempts: Self.wakeRecoveryMaxAttempts,
                attemptsLeft: attemptsLeft
            )
            let work = DispatchWorkItem { [weak self] in
                self?.recoverProxyAfterWake(
                    generation: generation,
                    attemptsLeft: attemptsLeft - 1
                )
            }
            pendingWakeRecoveryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: work)
            return
        }

        checkCoreHealthAfterWake { [weak self] health in
            guard let self = self,
                  generation == self.wakeRecoveryGeneration else { return }
            switch health {
            case .healthy:
                Logger.log("Wake recovery: core API is healthy")
                self.recordWakeRecoveryBreadcrumb("generation \(generation) healthy")
                self.finishHealthyWakeRecovery(generation: generation)
            case let .unhealthy(reason):
                guard attemptsLeft > 1 else {
                    Logger.log("Wake recovery: \(reason); restoring active proxy mode", level: .error)
                    self.recordWakeRecoveryBreadcrumb(
                        "generation \(generation) recovery triggered: \(reason)"
                    )
                    self.restoreCoreAfterWake(generation: generation)
                    return
                }

                let retryDelay = WakeRecoveryRetryPolicy.delay(
                    baseDelay: Self.wakeRecoveryRetryDelay,
                    maximumAttempts: Self.wakeRecoveryMaxAttempts,
                    attemptsLeft: attemptsLeft
                )
                Logger.log(
                    "Wake recovery: \(reason); retrying in \(retryDelay)s " +
                        "(\(attemptsLeft - 1) retries left)",
                    level: .warning
                )
                let work = DispatchWorkItem { [weak self] in
                    self?.recoverProxyAfterWake(
                        generation: generation,
                        attemptsLeft: attemptsLeft - 1
                    )
                }
                self.pendingWakeRecoveryWork = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + retryDelay,
                    execute: work
                )
            }
        }
    }

    private func recordWakeRecoveryBreadcrumb(
        _ stage: String,
        expectsProgressWithin timeout: TimeInterval? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        wakeRecoveryBreadcrumbLock.lock()
        wakeRecoveryBreadcrumbToken += 1
        let token = wakeRecoveryBreadcrumbToken
        wakeRecoveryBreadcrumb = stage
        wakeRecoveryDiagnosticSummary = stage
        wakeRecoveryBreadcrumbLock.unlock()
        Logger.log("Wake recovery breadcrumb: \(stage)", level: .debug)

        guard let timeout else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self else { return }
            self.wakeRecoveryBreadcrumbLock.lock()
            let hasNotAdvanced = self.wakeRecoveryBreadcrumbToken == token
            let currentStage = self.wakeRecoveryBreadcrumb
            self.wakeRecoveryBreadcrumbLock.unlock()
            guard hasNotAdvanced else { return }
            Logger.log(
                "Wake recovery watchdog: main-queue stage has not advanced from '\(currentStage)' for \(timeout)s",
                level: .warning
            )
        }
    }

    private func finishHealthyWakeRecovery(generation: Int) {
        if ConfigManager.shared.proxyPortAutoSet,
           !ConfigManager.shared.proxyShouldPaused.value,
           !ConfigManager.shared.isProxySetByOtherVariable.value || Settings.claudeProxyLockEnabled {
            wakeSystemProxyRecoveryRequested = true
            requestSystemProxyAutoRecovery()
        }

        if ConfigManager.shared.isEnhancedModeActive {
            if let launchID = activeEnhancedModeLaunchID {
                verifyTunStatus(
                    port: ConfigManager.shared.apiPort,
                    secret: ConfigManager.shared.apiSecret,
                    generation: enhancedModeGeneration,
                    launchID: launchID
                )
                overrideDNSForTun(generation: enhancedModeGeneration, launchID: launchID)
            }
        }

        if !ApiRequest.useDirectApi() {
            resetStreamApi()
        }

        runWakeDNSListenerLadder(WakeRecoveryLadder(generation: generation))
        scheduleProxyPathCheck(afterWake: generation)
    }

    /// A healthy control plane does not prove the DNS listener survived sleep.
    /// Reload the confirmed configuration in place once (the owned port plan
    /// keeps the DNS port stable) before falling back to a full restart, which
    /// is the step that can race for the DNS port.
    private func runWakeDNSListenerLadder(_ ladder: WakeRecoveryLadder) {
        guard ConfigManager.shared.isEnhancedModeActive,
              expectedEnhancedDNSPort > 0,
              !isWakeEnhancedModeRestarting,
              !isEnhancedModeRuntimeRecoveryPending else { return }
        let port = expectedEnhancedDNSPort
        WakeRecoveryLadderDriver.run(ladder, hooks: WakeRecoveryLadderDriver.Hooks(
            port: port,
            generation: { [unowned self] in self.wakeRecoveryGeneration },
            probe: { [weak self] report in
                DispatchQueue.global(qos: .utility).async {
                    let responding = self?.expectedEnhancedDNSPortResponses(port) != nil
                    DispatchQueue.main.async { report(responding) }
                }
            },
            reload: { [unowned self] done in
                self.recordWakeRecoveryBreadcrumb("DNS listener silent; in-place reload")
                self.updateConfig(showNotification: false, showError: false, completeHandler: done)
            },
            restart: { [unowned self] reason in self.captureAndRestartEnhancedMode(reason: reason) },
            log: { Logger.log("Wake recovery: \($0)", level: .warning) }
        ))
    }

    /// The core can be healthy while every selected node fails (stale node DNS,
    /// an expired subscription), which the DIRECT-only data-plane monitor cannot
    /// see. Probe the selected nodes once the wake has settled.
    private func scheduleProxyPathCheck(afterWake generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.proxyPathCheckDelayAfterWake) { [weak self] in
            guard let self = self,
                  generation == self.wakeRecoveryGeneration,
                  ConfigManager.shared.isRunning,
                  !self.isTerminating,
                  !self.isWakeEnhancedModeRestarting,
                  !self.isEnhancedModeRuntimeRecoveryPending else { return }
            self.runProxyPathRecovery(ProxyPathRecoveryLadder(generation: generation))
        }
    }

    private func runProxyPathRecovery(_ ladder: ProxyPathRecoveryLadder) {
        let configName = ConfigManager.selectConfigName
        ProxyPathRecoveryDriver.run(ladder, hooks: ProxyPathRecoveryDriver.Hooks(
            generation: { [unowned self] in self.wakeRecoveryGeneration },
            probe: { [unowned self] report in
                self.proxyPathSampler.sample(configName: configName) { verdict, samples in
                    let detail = samples.map { "\(BenchmarkProbeDiagnostic.safeNodeLabel($0.leaf))=\($0.failure.map { "\($0)" } ?? "ok")" }
                    let level: ClashLogLevel = (verdict == .healthy || verdict == .noSample) ? .info : .warning
                    Logger.log("[Proxy Path] verdict \(verdict): \(detail.isEmpty ? "no samples" : detail.joined(separator: ", "))", level: level)
                    report(verdict)
                }
            },
            flushDNSCache: { [unowned self] done in self.proxyPathSampler.flushDNSCache(completion: done) },
            reloadConfig: { [unowned self] done in
                guard !self.isConfigUpdating else { done("configuration update in progress"); return }
                self.updateConfig(showNotification: false, showError: false, completeHandler: done)
            },
            after: { delay, block in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block) },
            notify: { [unowned self] kind in self.notifyProxyPathFailure(kind) },
            log: { Logger.log("[Proxy Path] \($0)", level: .warning) }
        ))
    }

    private func notifyProxyPathFailure(_ kind: ProxyPathFailureKind) {
        guard proxyPathNotificationThrottle.shouldNotify(now: Date()) else {
            Logger.log("[Proxy Path] notification suppressed by throttle (\(kind))", level: .info)
            return
        }
        Logger.log("[Proxy Path] notification posted (\(kind))", level: .warning)
        let message: String
        switch kind {
        case .nodeResolution:
            message = NSLocalizedString("Proxy node hostnames cannot be resolved. The DNS cache was cleared and the configuration reloaded, but the problem remains. The subscription's DNS servers may be stale; update the subscription or switch configuration.", comment: "")
        case .unreachable:
            message = NSLocalizedString("Proxy nodes are not responding. Check the network, or switch node or configuration.", comment: "")
        case .unknown:
            message = NSLocalizedString("Proxy nodes are failing and the cause could not be determined. The DNS cache was cleared and the configuration reloaded, but the problem remains. Update the subscription or switch configuration.", comment: "")
        }
        NSUserNotificationCenter.default.post(
            title: NSLocalizedString("Proxy Path Check", comment: ""),
            info: message
        )
    }

    private func restoreCoreAfterWake(generation: Int) {
        guard generation == wakeRecoveryGeneration else { return }
        if Settings.enhancedMode || ConfigManager.shared.isEnhancedModeActive {
            Logger.log("Wake recovery: stopping and rebuilding Enhanced Mode")
            captureAndRestartEnhancedMode(
                reason: "wake/network recovery exhausted after core health failures"
            )
            return
        }

        Logger.log("Wake recovery: restarting built-in core")
        ConfigManager.shared.isRunning = false
        updateConfig(showNotification: false) { [weak self] error in
            guard let self = self,
                  generation == self.wakeRecoveryGeneration else { return }
            if let error = error {
                Logger.log("Wake recovery: built-in core restore failed: \(error)", level: .error)
                return
            }
            if ConfigManager.shared.proxyPortAutoSet,
               !ConfigManager.shared.proxyShouldPaused.value,
               !ConfigManager.shared.isProxySetByOtherVariable.value {
                self.wakeSystemProxyRecoveryRequested = true
                self.requestSystemProxyAutoRecovery()
            }
            self.resetStreamApi()
        }
    }

    private func checkCoreHealthAfterWake(complete: @escaping (WakeCoreHealth) -> Void) {
        guard let url = URL(string: ConfigManager.apiUrl.appending("/configs")) else {
            complete(.unhealthy("invalid core API URL"))
            return
        }
        var request = URLRequest(
            url: url,
            timeoutInterval: Self.enhancedModeHealthRequestTimeout
        )
        for header in ApiRequest.authHeader() {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard statusCode == 200 else {
                Logger.log("Wake recovery: /configs health failed status=\(statusCode), error=\(error?.localizedDescription ?? "none")", level: .warning)
                DispatchQueue.main.async {
                    complete(.unhealthy("core API is not responding"))
                }
                return
            }

            let enhancedModeExpected = Settings.enhancedMode ||
                ConfigManager.shared.isEnhancedModeActive
            guard enhancedModeExpected else {
                DispatchQueue.main.async {
                    complete(.healthy)
                }
                return
            }

            guard let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tun = root["tun"] as? [String: Any] else {
                DispatchQueue.main.async {
                    complete(.unhealthy("core API returned no TUN state"))
                }
                return
            }

            guard tun["enable"] as? Bool == true else {
                DispatchQueue.main.async {
                    complete(.unhealthy("core API reports TUN disabled"))
                }
                return
            }

            let device = tun["device"] as? String
            guard self.hasUsableEnhancedTunInterface(expectedDevice: device) else {
                let summary = self.tunInterfaceSummaryForLog()
                DispatchQueue.main.async {
                    complete(.unhealthy("TUN interface is unavailable (\(summary))"))
                }
                return
            }

            DispatchQueue.main.async {
                complete(.healthy)
            }
        }.resume()
    }

    private func restartEnhancedModeAfterWake(attemptsLeft: Int) {
        guard claudeLockChange == nil, !isTerminating, !isRestarting else { return }
        if attemptsLeft != Self.wakeEnhancedModeRestartMaxAttempts {
            continueEnhancedModeRecovery(attemptsLeft: attemptsLeft)
            return
        }
        guard !isWakeEnhancedModeRestarting, !isEnhancedModeRuntimeRecoveryPending,
              deferredAutomaticRecoveryID == nil,
              !isConfigUpdating, !isConfigUpdateQueued, selectionMemoryRestoration == nil,
              !ProxyGroupSelectionController.isAnyOperationInProgress else { return }
        if deferAutomaticRecoveryForModeQueue({ [weak self] in
            self?.restartEnhancedModeAfterWake(attemptsLeft: attemptsLeft)
        }) { return }
        isWakeEnhancedModeRestarting = true
        cancelActiveSpeedTest(reason: "Enhanced Mode core recovery")
        let configName = ConfigManager.selectConfigName
        // Explicit retry retains the original intent; a dead core cannot
        // provide a trustworthy new snapshot.
        if automaticRecoverySelections != nil, automaticRecoveryConfigName == configName {
            enhancedModeLifecycle.invalidate()
            didRestartHelperDuringEnhancedLaunch = false
            continueEnhancedModeRecovery(attemptsLeft: attemptsLeft)
            return
        }
        automaticRecoverySelections = nil
        automaticRecoveryConfigName = nil
        let recoveryID = UUID()
        automaticRecoveryID = recoveryID
        let generation = enhancedModeGeneration
        let context = ApiRequest.runtimeConfigContext()
        var saved = [String: String]()
        for record in ConfigManager.selectedProxyRecords where record.config == configName {
            saved[record.group] = record.selected
        }
        let confirmedRoot = lastConfirmedEnhancedData.flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { (try? Yams.load(yaml: $0)) as? [String: Any] }
        let groups = confirmedRoot?["proxy-groups"] as? [[String: Any]]
        let required = Set((groups ?? []).compactMap { group -> String? in
            guard group["type"] as? String == "select" else { return nil }
            return group["name"] as? String
        })
        let requireGlobal = (desiredOutboundMode ?? ConfigManager.selectOutBoundMode) == .global
        Logger.log("[Automatic Recovery] id=\(recoveryID) stage=capture begin trigger=\(automaticRecoveryTrigger) generation=\(generation)")
        ApiRequest.readRuntimeProxySnapshot(context: context) { [weak self] data, _ in
            guard let self, self.automaticRecoveryID == recoveryID,
                  self.enhancedModeGeneration == generation, !self.isTerminating, !self.isRestarting,
                  ConfigManager.selectConfigName == configName else { return }
            do {
                // No snapshot and no confirmed topology is not an empty policy.
                guard data != nil || confirmedRoot != nil else {
                    throw NSError(domain: "ClashFX.AutomaticRecovery", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "No confirmed proxy selection checkpoint is available."])
                }
                let selections = try AutomaticRecoverySelectionPolicy.checkpoint(
                    snapshotData: data, saved: saved, expectedSelectors: required, requireGlobal: requireGlobal
                )
                self.automaticRecoverySelections = selections
                self.automaticRecoveryConfigName = configName
                Logger.log("[Automatic Recovery] id=\(recoveryID) stage=capture accepted groups=\(selections.count) source=\(data == nil ? "profile-memory" : "fresh-runtime+profile-memory")")
                self.enhancedModeLifecycle.invalidate()
                self.didRestartHelperDuringEnhancedLaunch = false
                self.continueEnhancedModeRecovery(attemptsLeft: attemptsLeft)
            } catch {
                self.isWakeEnhancedModeRestarting = false
                self.automaticRecoveryID = nil
                self.automaticRecoveryNeedsRetry = true
                self.enhancedModeMenuItem.state = .mixed
                self.enhancedModeMenuItem.isEnabled = true
                self.enhancedModeRuntimeHealthSummary = "recovery blocked: proxy selections unconfirmed"
                Logger.log("[Automatic Recovery] id=\(recoveryID) stage=capture outcome=blocked code=checkpoint-unavailable old core retained; no fallback selection: \(error.localizedDescription)", level: .error)
                NSUserNotificationCenter.default.post(title: "ClashFX recovery paused",
                                                      info: "Proxy selections could not be confirmed. No fallback selection was applied; retry recovery after checking the profile.")
            }
        }
    }

    private func continueEnhancedModeRecovery(attemptsLeft: Int) {
        guard automaticRecoverySelections != nil,
              automaticRecoveryConfigName == ConfigManager.selectConfigName else { return }
        let generation = enhancedModeGeneration
        guard !isTerminating else { return }

        let wasActive = ConfigManager.shared.isEnhancedModeActive
        var attemptCompleted = false

        let retryOrFail: (String) -> Void = { [weak self] error in
            guard let self = self else { return }
            guard self.enhancedModeGeneration == generation, !self.isTerminating else { return }
            guard !attemptCompleted else { return }
            attemptCompleted = true
            if attemptsLeft > 1, Settings.enhancedMode {
                Logger.log(
                    "Wake recovery: Enhanced Mode rebuild failed: \(error). " +
                        "Retrying in \(Self.enhancedModeRestoreRetryDelay)s " +
                        "(\(attemptsLeft - 1) retries left)",
                    level: .warning
                )
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + Self.enhancedModeRestoreRetryDelay
                ) { [weak self] in
                    guard let self = self,
                          self.enhancedModeGeneration == generation,
                          !self.isTerminating else { return }
                    self.restartEnhancedModeAfterWake(attemptsLeft: attemptsLeft - 1)
                }
                return
            }

            self.isWakeEnhancedModeRestarting = false
            self.finishFailedEnhancedModeRestore(error: error)
        }

        enhancedModeMenuItem.isEnabled = false
        let stopAndRestart: () -> Void = { [weak self] in
            guard let self = self,
                  self.enhancedModeGeneration == generation,
                  !self.isTerminating else { return }
            self.stopExternalCoreBounded(
                isCurrent: {
                    generation == self.enhancedModeGeneration &&
                        !self.isTerminating &&
                        !attemptCompleted
                }
            ) { stopError in
                guard generation == self.enhancedModeGeneration,
                      !self.isTerminating,
                      !attemptCompleted else { return }
                if let stopError {
                    self.blockActiveEnhancedModeOwnership(
                        generation: generation,
                        reason: stopError
                    )
                    retryOrFail("Failed to confirm old Enhanced Mode core stopped: \(stopError)")
                    return
                }

                self.activeEnhancedModeClientLaunchID = nil
                self.activeEnhancedModeConfigPath = nil
                ConfigManager.shared.isEnhancedModeActive = false
                ConfigManager.shared.isRunning = false
                self.isCoreConfigSnapshotVerified = false
                self.refreshStatusItemViewStatus()

                let completion: (String?) -> Void = { [weak self] error in
                    guard let self = self else { return }
                    guard generation == self.enhancedModeGeneration, !self.isTerminating else { return }
                    guard !attemptCompleted else { return }
                    if let error {
                        retryOrFail(error)
                        return
                    }

                    attemptCompleted = true
                    self.isWakeEnhancedModeRestarting = false
                    self.enhancedModeMenuItem.isEnabled = true
                    self.enhancedModeMenuItem.state = .on
                    Logger.log("[Automatic Recovery] id=\(self.automaticRecoveryID?.uuidString ?? "unknown") stage=commit verified; proxy selections preserved")
                    self.automaticRecoverySelections = nil
                    self.automaticRecoveryConfigName = nil
                    self.automaticRecoveryID = nil
                    self.automaticRecoveryNeedsRetry = false
                    self.automaticRecoveryTrigger = "wake-or-network"
                    Logger.log("Wake recovery: Enhanced Mode rebuilt successfully")
                    self.scheduleEnhancedModePostToggleRefresh()
                }

                self.attemptEnableEnhancedMode(
                    attemptsLeft: 1,
                    alreadySuspended: true,
                    generation: generation,
                    completion: completion
                )
            }
        }

        if wasActive {
            restoreDNSAfterTun(
                reapplyTunIfLate: true,
                expectedGeneration: generation,
                completion: { error in
                    if let error {
                        self.blockActiveEnhancedModeOwnership(generation: generation, reason: error)
                        retryOrFail(error)
                    } else {
                        stopAndRestart()
                    }
                }
            )
        } else {
            stopAndRestart()
        }
    }

    @objc func healthCheckOnNetworkChange() {
        guard !isTerminating, !isRestarting, !isSpeedTesting, !isConfigUpdating,
              !isConfigUpdateQueued, !isEnhancedModeTransitionInProgress,
              !ProxyGroupSelectionController.isAnyOperationInProgress else { return }
        let generation = proxySelectionGeneration
        let apiURL = ConfigManager.apiUrl
        let configName = ConfigManager.selectConfigName
        let remoteID = RemoteControlManager.selectConfig?.uuid
        ApiRequest.getMergedProxyData { [weak self] proxyResp in
            guard let self, !self.isTerminating, !self.isRestarting,
                  self.proxySelectionGeneration == generation,
                  ConfigManager.apiUrl == apiURL, ConfigManager.selectConfigName == configName,
                  RemoteControlManager.selectConfig?.uuid == remoteID,
                  !self.isSpeedTesting, !self.isConfigUpdating, !self.isConfigUpdateQueued,
                  !self.isEnhancedModeTransitionInProgress,
                  !ProxyGroupSelectionController.isAnyOperationInProgress else { return }
            guard let proxyResp = proxyResp else { return }

            var providers = Set<ClashProxyName>()

            let groups = proxyResp.proxyGroups.filter(\.type.isAutoGroup)
            for group in groups {
                group.all?.compactMap {
                    proxyResp.proxiesMap[$0]?.enclosingProvider?.name
                }.forEach {
                    providers.insert($0)
                }
            }

            for group in groups {
                Logger.log("Start auto health check for group \(group.name)")
                ApiRequest.healthCheck(proxy: group.name)
            }

            for provider in providers {
                Logger.log("Start auto health check for provider \(provider)")
                ApiRequest.healthCheck(proxy: provider)
            }
        }
    }
}

// MARK: Main actions

extension AppDelegate {
    @IBAction func actionDashboard(_ sender: NSMenuItem?) {
        DispatchQueue.main.async {
            ClashWindowController<ClashWebViewContoller>.create().showWindow(sender)
        }
    }

    @IBAction func actionConnections(_ sender: NSMenuItem?) {
        if #available(macOS 10.15, *) {
            DispatchQueue.main.async {
                ClashWindowController<DashboardViewController>.create().showWindow(sender)
            }
        }
    }

    @IBAction func actionToggleEnhancedMode(_ sender: NSMenuItem?) {
        guard ownsRuntimeControl, !isEnhancedModeTransitionInProgress, !isConfigUpdating,
              !ProxyGroupSelectionController.isAnyOperationInProgress,
              !isTerminating, !isRestarting else { return }
        if retryAutomaticRecoveryIfNeeded() { return }
        guard !isConfigUpdateQueued else { return }
        if startupCoreHandoffRetryAvailable, !ConfigManager.shared.isRunning {
            retryStartupCoreHandoff(resetRecoveryBudget: true)
            return
        }
        // A failed close must retry the entire handoff under a fresh lifecycle
        // token. Resuming config.yaml alone must never publish bootstrap DIRECT.
        let retryBuiltInHandoff = isBuiltInCoreResumeRetryAvailable && !ConfigManager.shared.isRunning
        // A locked Claude route requires TUN; a stopped-core retry must still
        // be able to start Enhanced Mode instead of requesting a forbidden close.
        let newState = retryBuiltInHandoff
            ? (Settings.enhancedMode || Settings.claudeProxyLockEnabled)
            : !Settings.enhancedMode
        guard newState || !Settings.claudeProxyLockEnabled else {
            presentClaudeProxyLockProtectionNotice()
            return
        }
        guard ConfigManager.shared.isRunning || enhancedModeOwnershipBlock != nil || retryBuiltInHandoff else { return }
        enhancedModeMenuItem.isEnabled = false

        let completion: (UInt64, String?) -> Void = { [weak self] generation, error in
            guard let self = self else { return }
            guard EnhancedModeLifecyclePolicy.shouldApplyLifecycleCompletion(
                generation: generation,
                currentGeneration: self.enhancedModeGeneration,
                isTerminating: self.isTerminating || self.isRestarting
            ) else { return }
            self.enhancedModeMenuItem.isEnabled = true
            if let error = error {
                let coreRetained = ConfigManager.shared.isEnhancedModeActive || self.enhancedModeOwnershipBlock != nil
                Settings.enhancedMode = coreRetained
                self.enhancedModeMenuItem.state = ConfigManager.shared.isEnhancedModeActive
                    ? .on : ((self.enhancedModeOwnershipBlock != nil || self.isBuiltInCoreResumeRetryAvailable) ? .mixed : .off)
                Logger.log("Enhanced Mode toggle failed: \(error)", level: .error)
                self.presentEnhancedModeToggleError(error, attemptedEnable: newState)
            } else {
                Settings.enhancedMode = newState
                self.enhancedModeMenuItem.state = newState ? .on : .off
                Logger.log("Enhanced Mode \(newState ? "enabled" : "disabled")")
                let info = newState ? "Enhanced Mode Enabled" : "Enhanced Mode Disabled"
                NSUserNotificationCenter.default
                    .post(title: NSLocalizedString("Enhanced Mode", comment: ""),
                          info: NSLocalizedString(info, comment: ""))
            }
            self.scheduleEnhancedModePostToggleRefresh()
        }

        if newState {
            enableEnhancedMode(completion: completion)
        } else {
            disableEnhancedMode(persistDisabledWhenStopped: true, completion: completion)
        }
    }

    private func presentEnhancedModeToggleError(_ error: String, attemptedEnable: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.icon = NSApp.applicationIconImage
        alert.messageText = NSLocalizedString(
            attemptedEnable ? "Failed to Start Enhanced Mode" : "Failed to Stop Enhanced Mode",
            comment: ""
        )

        let errorPrefix = "error:"
        let normalizedError = (error.hasPrefix(errorPrefix)
            ? String(error.dropFirst(errorPrefix.count))
            : error)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let invalidExcludePrefix = "invalid TUN route exclude entries:"
        let invalidExcludeEntries: String?
        if normalizedError.hasPrefix(invalidExcludePrefix) {
            invalidExcludeEntries = String(normalizedError.dropFirst(invalidExcludePrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            invalidExcludeEntries = nil
        }

        let shouldOfferSettings = invalidExcludeEntries?.isEmpty == false
        if let invalidExcludeEntries, shouldOfferSettings {
            alert.informativeText = String(
                format: NSLocalizedString(
                    "TUN Route Exclude contains invalid entries:\n%@\n\nSeparate entries with commas or new lines, or reset the list.",
                    comment: ""
                ),
                invalidExcludeEntries
            )
            alert.addButton(withTitle: NSLocalizedString("Open Settings", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        } else {
            alert.informativeText = normalizedError
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if shouldOfferSettings, response == .alertFirstButtonReturn {
            actionMoreSetting(alert)
        }
    }

    private func installTurnOffProxyMenuItem() {
        let item = NSMenuItem(
            title: NSLocalizedString("Turn Off All Proxy Modes", comment: ""),
            action: #selector(actionTurnOffAllProxyModes(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.toolTip = NSLocalizedString(
            "Disable System Proxy and Enhanced Mode together",
            comment: ""
        )

        let parentMenu = proxySettingMenuItem.menu ?? statusMenu
        let insertIndex = parentMenu?.index(of: proxySettingMenuItem) ?? -1
        if let menu = parentMenu, insertIndex >= 0 {
            menu.insertItem(item, at: insertIndex)
        } else {
            statusMenu.addItem(item)
        }
        turnOffProxyMenuItem = item
    }

    @objc func actionTurnOffAllProxyModes(_ sender: Any?) {
        guard claudeLockChange == nil else { return }
        guard !Settings.claudeProxyLockEnabled else {
            presentClaudeProxyLockProtectionNotice()
            return
        }
        if ConfigManager.shared.proxyPortAutoSet || ConfigManager.shared.isProxySetByOtherVariable.value {
            ConfigManager.shared.isProxySetByOtherVariable.accept(false)
            SystemProxyManager.shared.disableProxy(result: { success in
                guard success else {
                    Logger.log("turning off system proxy failed; retaining proxy state for retry", level: .error)
                    return
                }
                ConfigManager.shared.proxyPortAutoSet = false
                self.proxySettingMenuItem.state = .off
            })
        }

        guard Settings.enhancedMode || ConfigManager.shared.isEnhancedModeActive else {
            refreshStatusItemViewStatus(systemProxyActive: false)
            return
        }

        enhancedModeMenuItem.isEnabled = false
        disableEnhancedMode(persistDisabledWhenStopped: true) { [weak self] generation, error in
            guard let self = self,
                  EnhancedModeLifecyclePolicy.shouldApplyLifecycleCompletion(
                      generation: generation,
                      currentGeneration: self.enhancedModeGeneration,
                      isTerminating: self.isTerminating || self.isRestarting
                  ) else { return }
            self.enhancedModeMenuItem.isEnabled = true
            if let error = error {
                Logger.log("Turn off proxy modes failed: \(error)", level: .error)
                NSUserNotificationCenter.default.postConfigErrorNotice(msg: error)
                return
            }
            Settings.enhancedMode = false
            self.enhancedModeMenuItem.state = .off
            Logger.log("All proxy modes disabled")
            self.scheduleEnhancedModePostToggleRefresh()
        }
    }

    @objc private func actionDNSDiagnostics(_ sender: NSMenuItem) {
        DNSDiagnosticsPanel.present()
    }

    private func installLabHelpMenuItems() {
        guard let parent = helpMenuItem.submenu ?? helpMenuItem.menu else { return }

        let nodeDiagnostic = NSMenuItem(
            title: NSLocalizedString("Single-node Benchmark Diagnostic…", comment: ""),
            action: #selector(actionSingleNodeDiagnostic(_:)), keyEquivalent: ""
        )
        nodeDiagnostic.target = self
        parent.addItem(nodeDiagnostic)

        let dnsDiagnostics = NSMenuItem(
            title: NSLocalizedString("DNS Diagnostics…", comment: ""),
            action: #selector(actionDNSDiagnostics(_:)), keyEquivalent: ""
        )
        dnsDiagnostics.target = self
        parent.addItem(dnsDiagnostics)

        let sep = NSMenuItem.separator()
        parent.addItem(sep)
        labHelpSeparator = sep

        let feedback = NSMenuItem(
            title: NSLocalizedString("Send Feedback…", comment: ""),
            action: #selector(actionLabSendFeedback(_:)),
            keyEquivalent: ""
        )
        feedback.target = self
        parent.addItem(feedback)
        labHelpMenuItems.append(feedback)
        labFeedbackMenuItem = feedback

        let copyDiag = NSMenuItem(
            title: NSLocalizedString("Copy Diagnostic Info…", comment: ""),
            action: #selector(actionLabCopyDiagnostic(_:)),
            keyEquivalent: ""
        )
        copyDiag.target = self
        parent.addItem(copyDiag)
        labHelpMenuItems.append(copyDiag)
        labCopyDiagMenuItem = copyDiag

        let crashLogs = NSMenuItem(
            title: NSLocalizedString("Open Crash Log Folder", comment: ""),
            action: #selector(actionLabOpenCrashLogs(_:)),
            keyEquivalent: ""
        )
        crashLogs.target = self
        parent.addItem(crashLogs)
        labHelpMenuItems.append(crashLogs)
        labCrashLogsMenuItem = crashLogs

        if AutoUpgradeManager.isLabBuild {
            let rollback = NSMenuItem(
                title: NSLocalizedString("Roll Back to Stable…", comment: ""),
                action: #selector(actionLabRollback(_:)),
                keyEquivalent: ""
            )
            rollback.target = self
            parent.addItem(rollback)
            labHelpMenuItems.append(rollback)
            labRollbackMenuItem = rollback
        }
    }

    @objc private func actionLabSendFeedback(_ sender: Any) {
        LabSupport.openGitHubIssueWithTemplate()
    }

    @objc private func actionSingleNodeDiagnostic(_ sender: Any) {
        ProxyNodeDiagnosticAction.shared.present()
    }

    @objc private func actionLabCopyDiagnostic(_ sender: Any) {
        LabSupport.copyDiagnosticToPasteboardWithPreview()
    }

    @objc private func actionLabOpenCrashLogs(_ sender: Any) {
        LabSupport.openCrashLogFolder()
    }

    @objc private func actionLabRollback(_ sender: Any) {
        LabSupport.presentRollbackDialog()
    }

    private func installAdvancedTunMenuItem() {
        let item = NSMenuItem(
            title: NSLocalizedString("Advanced TUN Settings…", comment: ""),
            action: #selector(showAdvancedTunSettings(_:)),
            keyEquivalent: ""
        )
        item.target = self
        let parentMenu = enhancedModeMenuItem.menu ?? statusMenu
        let insertIndex = (parentMenu?.index(of: enhancedModeMenuItem) ?? -1) + 1
        if let menu = parentMenu, insertIndex > 0 {
            menu.insertItem(item, at: insertIndex)
        } else {
            statusMenu.addItem(item)
        }
        advancedTunMenuItem = item
    }

    private func installBypassChineseAppsMenuItem() {
        let item = NSMenuItem(
            title: NSLocalizedString("Bypass Common Chinese Apps", comment: ""),
            action: #selector(actionToggleBypassChineseApps(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.state = Settings.bypassChineseApps ? .on : .off
        item.toolTip = NSLocalizedString(
            "Requires Enhanced Mode (uses PROCESS-NAME rules)",
            comment: ""
        )
        let parentMenu = enhancedModeMenuItem.menu ?? statusMenu
        let anchor = advancedTunMenuItem ?? enhancedModeMenuItem
        let insertIndex = (parentMenu?.index(of: anchor!) ?? -1) + 1
        if let menu = parentMenu, insertIndex > 0 {
            menu.insertItem(item, at: insertIndex)
        } else {
            statusMenu.addItem(item)
        }
        bypassChineseAppsMenuItem = item
    }

    private func installClaudeProxyLockMenuItem() {
        let item = NSMenuItem(
            title: NSLocalizedString("Claude Proxy Lock…", comment: ""),
            action: #selector(showClaudeProxyLockSettings(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.state = Settings.claudeProxyLockEnabled ? .on : .off
        item.toolTip = NSLocalizedString(
            "Pin Claude traffic to one proxy and block fallback",
            comment: ""
        )
        let parentMenu = enhancedModeMenuItem.menu ?? statusMenu
        let anchor = bypassChineseAppsMenuItem ?? advancedTunMenuItem ?? enhancedModeMenuItem
        let insertIndex = (parentMenu?.index(of: anchor!) ?? -1) + 1
        if let menu = parentMenu, insertIndex > 0 {
            menu.insertItem(item, at: insertIndex)
        } else {
            statusMenu.addItem(item)
        }
        claudeProxyLockMenuItem = item
    }

    @objc private func showClaudeProxyLockSettings(_ sender: Any?) {
        guard canSwitchProxyControlScope else { return }
        guard ConfigManager.shared.isRunning else {
            offerClaudeProxyLockDisableIfNeeded(
                message: NSLocalizedString("Proxy core is not running.", comment: "")
            )
            return
        }

        let generation = proxySelectionGeneration
        let configName = ConfigManager.selectConfigName
        let apiURL = ConfigManager.apiUrl
        let remoteID = RemoteControlManager.selectConfig?.uuid
        let isCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.canSwitchProxyControlScope && self.proxySelectionGeneration == generation &&
                ConfigManager.selectConfigName == configName && ConfigManager.apiUrl == apiURL &&
                RemoteControlManager.selectConfig?.uuid == remoteID
        }
        let session = ApiRequest.BenchmarkSession()
        ApiRequest.getMergedProxyData(session: session, timeout: 10) { [weak self] response in
            session.terminate()
            guard let self, isCurrent() else { return }
            guard let response = response else {
                self.offerClaudeProxyLockDisableIfNeeded(
                    message: NSLocalizedString("Could not load the proxy list.", comment: "")
                )
                return
            }

            let targets = response.proxies
                .filter {
                    !ClashProxyType.isProxyGroup($0) &&
                        !ClashProxyType.isBuiltInProxy($0) &&
                        $0.hidden != true &&
                        ClaudeProxyLockPolicy.isValidTarget($0.name)
                }
                .map(\.name)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

            guard !targets.isEmpty else {
                self.offerClaudeProxyLockDisableIfNeeded(
                    message: NSLocalizedString("No eligible proxy nodes are available.", comment: "")
                )
                return
            }

            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Claude Proxy Lock", comment: "")
            alert.informativeText = NSLocalizedString(
                "Choose one concrete proxy node. ClashFX will force Claude Desktop, Claude Code, and Anthropic web domains through it in Enhanced Mode. If that node or ClashFX fails, protected traffic is blocked instead of falling back. While enabled, Rule mode, Enhanced Mode, and System Proxy cannot be turned off. Browser extensions, manually configured app proxies, and software that ignores macOS networking settings remain outside this protection.",
                comment: ""
            )

            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 380, height: 26))
            popup.addItems(withTitles: targets)
            if let index = targets.firstIndex(of: Settings.claudeProxyLockTarget) {
                popup.selectItem(at: index)
            }
            alert.accessoryView = popup
            alert.addButton(withTitle: NSLocalizedString(
                Settings.claudeProxyLockEnabled ? "Apply Lock" : "Enable Lock",
                comment: ""
            ))
            if Settings.claudeProxyLockEnabled {
                alert.addButton(withTitle: NSLocalizedString("Disable Lock", comment: ""))
            }
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

            NSApp.activate(ignoringOtherApps: true)
            let result = alert.runModal()
            guard isCurrent() else { return }
            if result == .alertFirstButtonReturn, let target = popup.selectedItem?.title {
                self.applyClaudeProxyLock(enabled: true, target: target)
            } else if Settings.claudeProxyLockEnabled, result == .alertSecondButtonReturn {
                self.applyClaudeProxyLock(enabled: false, target: Settings.claudeProxyLockTarget)
            }
        }
    }

    private func offerClaudeProxyLockDisableIfNeeded(message: String) {
        guard Settings.claudeProxyLockEnabled else {
            NSAlert.alert(with: message)
            return
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Claude Proxy Lock", comment: "")
        alert.informativeText = message
        alert.addButton(withTitle: NSLocalizedString("Disable Lock", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            applyClaudeProxyLock(enabled: false, target: Settings.claudeProxyLockTarget)
        }
    }

    private func isCurrentClaudeLockChange(_ change: ClaudeLockChange) -> Bool {
        claudeLockChange === change && ownsRuntimeControl && !isTerminating && !isRestarting &&
            RemoteControlManager.selectConfig == nil && change.configName == ConfigManager.selectConfigName &&
            change.generation == enhancedModeGeneration
    }

    private func applyClaudeProxyLock(enabled: Bool, target: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard ownsRuntimeControl, !isEnhancedModeTransitionInProgress, !isConfigUpdating,
              !isConfigUpdateQueued, !isRestoringProxySelection, !userSystemProxyChangeInProgress,
              !ProxyGroupSelectionController.isAnyOperationInProgress,
              !isOutboundModeChangeInFlight, outboundModeChangeQueue.isEmpty,
              !isTerminating, !isRestarting,
              RemoteControlManager.selectConfig == nil else { return }
        let change = ClaudeLockChange(enabled: enabled, target: target,
                                      generation: enhancedModeGeneration)
        invalidateProxyInteractionScope(reason: "Claude Proxy Lock change")
        claudeLockChange = change
        claudeProxyLockMenuItem?.isEnabled = false
        cancelActiveSpeedTest(reason: "core transition", refreshMenu: false)

        // Validate the complete patched graph before touching a healthy core or
        // System Proxy. The user's saved preferences remain unchanged throughout.
        ConfigManager.getConfigPath(configName: change.configName) { [weak self] sourcePath in
            guard let self else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let output = kConfigFolderPath + ".claude_lock_check.\(UUID().uuidString).yaml"
                let patch = self.writeRuntimePatchedConfigIfNeeded(
                    for: change.configName, sourcePath: sourcePath, includeRulePatch: false,
                    outputPath: output, lockSettings: change.requested
                )
                try? FileManager.default.removeItem(atPath: output)
                DispatchQueue.main.async {
                    guard self.isCurrentClaudeLockChange(change) else {
                        self.finishClaudeLockChange(change, failure: .init(
                            primary: "Claude Proxy Lock change was superseded.",
                            restorationErrors: [], cancelled: true
                        ))
                        return
                    }
                    if let error = patch.error {
                        self.finishClaudeLockChange(change, failure: .init(
                            primary: error, restorationErrors: [], cancelled: false
                        ))
                        return
                    }
                    SystemProxyManager.shared.captureCheckpoint { result in
                        guard self.isCurrentClaudeLockChange(change) else {
                            self.finishClaudeLockChange(change, failure: .init(
                                primary: "Claude Proxy Lock change was superseded.",
                                restorationErrors: [], cancelled: true
                            ))
                            return
                        }
                        switch result {
                        case let .failure(error):
                            self.finishClaudeLockChange(change, failure: .init(
                                primary: error.localizedDescription, restorationErrors: [], cancelled: false
                            ))
                        case let .success(checkpoint):
                            change.checkpoint = checkpoint
                            change.proxyPortAutoSet = ConfigManager.shared.proxyPortAutoSet
                            change.proxyWasExternal = ConfigManager.shared.isProxySetByOtherVariable.value
                            self.beginClaudeLockTransaction(change)
                        }
                    }
                }
            }
        }
    }

    private func beginClaudeLockTransaction(_ change: ClaudeLockChange) {
        let transaction = ClaudeProxyLockTransaction(dependencies: .init(
            isCurrent: { [weak self] in self?.isCurrentClaudeLockChange(change) == true },
            applyRuntime: { [weak self] done in
                guard let self else { done("Application unavailable."); return }
                change.runtimeTouched = true
                self.applyClaudeLockRuntime(change, completion: done)
            },
            applySystemProxy: { [weak self] done in
                guard let self else { done("Application unavailable."); return }
                guard change.requested.enabled else { done(nil); return }
                self.enableSystemProxyForClaudeLock(change: change, completion: done)
            },
            prepareRollback: { change.restoring = true },
            restoreRuntime: { [weak self] done in
                guard let self else { done("Application unavailable."); return }
                self.restoreClaudeLockRuntime(change, completion: done)
            },
            restoreSystemProxy: { [weak self] done in
                guard let self, let checkpoint = change.checkpoint else {
                    done("The original System Proxy checkpoint is unavailable."); return
                }
                SystemProxyManager.shared.restoreCheckpoint(
                    checkpoint, isCurrent: { self.isCurrentClaudeLockChange(change) }
                ) { success in
                    done(success ? nil : "Could not restore the original System Proxy settings.")
                }
            },
            commit: {
                Settings.claudeProxyLockTarget = change.requested.target
                Settings.claudeProxyLockEnabled = change.requested.enabled
                Settings.enhancedMode = change.requested.enhanced
                ConfigManager.selectOutBoundMode = change.requested.mode
                if change.requested.enabled {
                    ConfigManager.shared.proxyPortAutoSet = true
                    ConfigManager.shared.isProxySetByOtherVariable.accept(false)
                }
            },
            finished: { [weak self] failure in self?.finishClaudeLockChange(change, failure: failure) }
        ))
        claudeLockTransaction = transaction
        transaction.start()
    }

    private func applyClaudeLockRuntime(_ change: ClaudeLockChange, completion: @escaping (String?) -> Void) {
        let reload: () -> Void = {
            self.reloadClaudeLockRuntime(change, completion: completion)
        }
        if change.requested.enhanced {
            if ConfigManager.shared.isEnhancedModeActive {
                // Reuse the live listener instead of Enhanced -> built-in ->
                // Enhanced handoffs that unnecessarily contend for port 7890.
                reload()
            } else {
                enableEnhancedMode { _, error in
                    guard self.isCurrentClaudeLockChange(change) else {
                        completion("Claude Proxy Lock change was superseded."); return
                    }
                    if let error { completion(error); return }
                    reload()
                }
                change.generation = enhancedModeGeneration
            }
        } else if isEnhancedModeCleanupRequired {
            disableEnhancedMode { _, error in
                guard self.isCurrentClaudeLockChange(change) else {
                    completion("Claude Proxy Lock change was superseded."); return
                }
                if let error { completion(error); return }
                reload()
            }
            change.generation = enhancedModeGeneration
        } else {
            if !ConfigManager.shared.isRunning {
                startProxy()
                guard ConfigManager.shared.isRunning else {
                    completion("Could not start the built-in core to disable Claude Proxy Lock.")
                    return
                }
            }
            reload()
        }
    }

    private func reloadClaudeLockRuntime(_ change: ClaudeLockChange, completion: @escaping (String?) -> Void) {
        guard isCurrentClaudeLockChange(change) else {
            completion("Claude Proxy Lock change was superseded."); return
        }
        requestConfigUpdateApplyingRuntimePatch(configName: change.configName) { error in
            guard self.isCurrentClaudeLockChange(change) else {
                completion("Claude Proxy Lock change was superseded."); return
            }
            if let error { completion(error); return }
            self.enqueueOutboundModeChange(
                mode: change.runtimeSettings.mode, source: .configReload, closeConnections: false
            ) { success in
                completion(success ? nil : "Could not apply the proxy mode for Claude Proxy Lock.")
            }
        }
    }

    private func restoreClaudeLockRuntime(_ change: ClaudeLockChange, completion: @escaping (String?) -> Void) {
        guard change.runtimeTouched else { completion(nil); return }
        let restore: () -> Void = {
            guard self.isCurrentClaudeLockChange(change) else {
                completion("Claude Proxy Lock recovery was superseded."); return
            }
            if change.wasEnhancedActive {
                self.enableEnhancedMode { _, error in
                    guard self.isCurrentClaudeLockChange(change) else {
                        completion("Claude Proxy Lock recovery was superseded."); return
                    }
                    if let error { completion(error); return }
                    self.reloadClaudeLockRuntime(change, completion: completion)
                }
                change.generation = self.enhancedModeGeneration
            } else {
                if !change.wasRunning {
                    clashPauseCallbacks()
                    clashSuspendCore()
                    ConfigManager.shared.isRunning = false
                    self.refreshStatusItemViewStatus()
                    completion(nil)
                    return
                }
                if !ConfigManager.shared.isRunning, change.wasRunning { self.startProxy() }
                guard ConfigManager.shared.isRunning else {
                    completion(change.wasRunning ? "Could not restore the original built-in core." : nil)
                    return
                }
                self.reloadClaudeLockRuntime(change, completion: completion)
            }
        }
        let restart: () -> Void = {
            if self.isEnhancedModeCleanupRequired {
                self.disableEnhancedMode { _, error in
                    guard self.isCurrentClaudeLockChange(change) else {
                        completion("Claude Proxy Lock recovery was superseded."); return
                    }
                    if let error {
                        // Never start a second core while stop ownership remains
                        // uncertain. The existing lifecycle guard owns that fence.
                        if self.isEnhancedModeCleanupRequired { completion(error); return }
                        if !change.wasEnhancedActive { completion(error); return }
                    }
                    restore()
                }
                change.generation = self.enhancedModeGeneration
            } else if let block = self.enhancedModeOwnershipBlock {
                self.reconcileUncertainEnhancedCoreOwnership(block) { error in
                    if let error { completion(error); return }
                    restore()
                }
            } else {
                restore()
            }
        }
        if change.wasEnhancedActive, ConfigManager.shared.isEnhancedModeActive,
           enhancedModeOwnershipBlock == nil {
            reloadClaudeLockRuntime(change) { error in
                if error == nil { completion(nil) } else { restart() }
            }
        } else {
            restart()
        }
    }

    private func finishClaudeLockChange(_ change: ClaudeLockChange, failure: ClaudeProxyLockTransaction.Failure?) {
        guard claudeLockChange === change else { return }
        if let failure, !failure.cancelled {
            ConfigManager.selectOutBoundMode = change.persistedMode
            ConfigManager.shared.proxyPortAutoSet = change.proxyPortAutoSet
            ConfigManager.shared.isProxySetByOtherVariable.accept(change.proxyWasExternal)
        }
        claudeLockChange = nil
        resetSystemProxyAutoRecovery()
        requestSystemProxyAutoRecovery()
        claudeLockTransaction = nil
        claudeProxyLockMenuItem?.isEnabled = true
        claudeProxyLockMenuItem?.state = Settings.claudeProxyLockEnabled ? .on : .off
        enhancedModeMenuItem.state = ConfigManager.shared.isEnhancedModeActive ? .on : .off
        refreshStatusItemViewStatus()
        scheduleEnhancedModePostToggleRefresh()
        guard let failure, !failure.cancelled, !isTerminating, !isRestarting else { return }
        var message = failure.primary
        if change.runtimeTouched {
            if failure.restorationErrors.isEmpty {
                message += "\n" + NSLocalizedString("The previous proxy state was restored.", comment: "")
            } else {
                message += "\n" + String(format: NSLocalizedString(
                    "Restoring the previous proxy state also failed: %@", comment: ""
                ), failure.restorationErrors.joined(separator: "; "))
            }
        }
        presentClaudeProxyLockApplyError(message)
    }

    private func enableSystemProxyForClaudeLock(
        change: ClaudeLockChange? = nil,
        completion: ((String?) -> Void)? = nil
    ) {
        guard change != nil || claudeLockChange == nil else { return }
        let config = ConfigManager.shared.currentConfig
        SystemProxyManager.shared.enableProxy(
            port: config?.usedHttpPort ?? 0, socksPort: config?.usedSocksPort ?? 0,
            replacingExternalProxy: ConfigManager.shared.isProxySetByOtherVariable.value
        ) { [weak self] success in
            guard let self else { return }
            if let change, !self.isCurrentClaudeLockChange(change) {
                completion?("Claude Proxy Lock change was superseded."); return
            }
            guard success else {
                let error = NSLocalizedString("Could not enable System Proxy.", comment: "")
                if let completion { completion(error) } else { self.presentClaudeProxyLockApplyError(error) }
                return
            }
            if change == nil {
                ConfigManager.shared.isProxySetByOtherVariable.accept(false)
                ConfigManager.shared.proxyPortAutoSet = true
            }
            completion?(nil)
        }
    }

    private func presentClaudeProxyLockProtectionNotice() {
        NSAlert.alert(with: NSLocalizedString(
            "Claude Proxy Lock is protecting this setting. Disable the lock first.",
            comment: ""
        ))
    }

    private func presentClaudeProxyLockApplyError(_ error: String) {
        Logger.log("Claude Proxy Lock apply failed: \(error)", level: .error)
        NSAlert.alert(with: String(
            format: NSLocalizedString("Claude Proxy Lock could not be fully applied: %@", comment: ""),
            error
        ))
    }

    @objc func actionToggleBypassChineseApps(_ sender: NSMenuItem) {
        guard claudeLockChange == nil else { return }
        let newState = !Settings.bypassChineseApps
        Settings.bypassChineseApps = newState
        bypassChineseAppsMenuItem?.state = newState ? .on : .off
        Logger.log("Bypass Common Chinese Apps \(newState ? "enabled" : "disabled")")

        if Settings.enhancedMode {
            disableEnhancedMode { [weak self] generation, error in
                guard let self = self,
                      EnhancedModeLifecyclePolicy.shouldApplyLifecycleCompletion(
                          generation: generation,
                          currentGeneration: self.enhancedModeGeneration,
                          isTerminating: self.isTerminating || self.isRestarting
                      ) else { return }
                guard error == nil else { return }
                self.enableEnhancedMode { _, _ in
                }
            }
        }
    }

    @objc func showAdvancedTunSettings(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Advanced TUN Settings", comment: "")
        let advancedTunInfo = "MTU 1500 matches the real internet path; 4064 is the macOS utun ceiling. " +
            "Pinning Interface avoids the macOS sleep/wake auto-detect bug. " +
            "Use Custom Config keeps your config file as-is; " +
            "Enhanced Mode still verifies TUN and applies macOS DNS override. " +
            "Toggle Enhanced Mode off then on to apply."
        alert.informativeText = NSLocalizedString(
            advancedTunInfo,
            comment: ""
        )
        alert.addButton(withTitle: NSLocalizedString("Apply", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

        let mtuField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        mtuField.placeholderString = "1500"
        mtuField.stringValue = "\(Settings.tunMTU)"

        let mtuLabel = NSTextField(labelWithString: String(
            format: NSLocalizedString("TUN MTU (%d–%d):", comment: ""),
            Settings.minTunMTU, Settings.maxTunMTU
        ))

        let ifaceField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        ifaceField.placeholderString = "en0"
        ifaceField.stringValue = Settings.tunInterfaceName

        let ifaceLabel = NSTextField(labelWithString: NSLocalizedString(
            "Interface (empty = auto-detect):",
            comment: ""
        ))

        let customConfigButton = NSButton(
            checkboxWithTitle: NSLocalizedString("Use Custom Config as-is", comment: ""),
            target: nil,
            action: nil
        )
        customConfigButton.state = Settings.enhancedModeUseCustomConfig ? .on : .off
        customConfigButton.toolTip = NSLocalizedString(
            "Requires your config to define tun, DNS hijack/fake-ip DNS, external-controller, and LAN binding correctly. ClashFX will still apply and restore macOS DNS while Enhanced Mode is on.",
            comment: ""
        )

        let stack = NSStackView(views: [mtuLabel, mtuField, ifaceLabel, ifaceField, customConfigButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: 140)

        alert.accessoryView = stack

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let trimmedMTU = mtuField.stringValue.trimmingCharacters(in: .whitespaces)
        if let mtu = Int(trimmedMTU), mtu >= Settings.minTunMTU, mtu <= Settings.maxTunMTU {
            Settings.tunMTU = mtu
        } else if !trimmedMTU.isEmpty {
            NSUserNotificationCenter.default.postConfigErrorNotice(
                msg: NSLocalizedString("Invalid MTU. Kept previous value.", comment: "")
            )
        }
        Settings.tunInterfaceName = ifaceField.stringValue.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        Settings.enhancedModeUseCustomConfig = customConfigButton.state == .on
    }

    private func enableEnhancedMode(
        preservingRestoreGeneration restoreGeneration: UInt64? = nil,
        completion: @escaping (UInt64, String?) -> Void
    ) {
        if let restoreGeneration,
           !enhancedModeLifecycle.isCurrentRestore(
               restoreGeneration,
               isTerminating: isTerminating
           ) {
            completion(enhancedModeGeneration, "Enhanced Mode launch cancelled: restore superseded")
            return
        }
        if !ConfigManager.shared.isEnhancedModeActive {
            guard !runtimeConfigTransactions.isUncertain else {
                completion(enhancedModeGeneration, "Restart the unconfirmed built-in core before enabling Enhanced Mode")
                return
            }
            captureBuiltInRecoveryCheckpoint()
        }
        enhancedPreparationProfileName = ConfigManager.selectConfigName
        // Retry only after exact prior launch cleanup; new incarnations may prefer
        // old confirmed endpoints but must recheck availability before reuse.
        cancelActiveSpeedTest(reason: "core transition", refreshMenu: false)
        completeActiveEnhancedModeLaunch("Enhanced Mode launch superseded by a newer request")
        didRestartHelperDuringEnhancedLaunch = false
        let generation: UInt64
        if let restoreGeneration {
            guard !isTerminating,
                  let restoredLaunchGeneration = enhancedModeLifecycle.beginRestoredLaunch(
                      restoreGeneration: restoreGeneration
                  ) else {
                completion(enhancedModeGeneration, "Enhanced Mode launch cancelled: restore superseded")
                return
            }
            generation = restoredLaunchGeneration
        } else {
            generation = enhancedModeLifecycle.beginLaunch()
        }
        let progressID = UUID()
        let progressText = restoreGeneration == nil
            ? NSLocalizedString("Starting Enhanced Mode…", comment: "")
            : NSLocalizedString("Restoring Enhanced Mode…", comment: "")
        beginRuntimeTransitionStatus(progressText, id: progressID)
        isEnhancedModeRuntimeRecoveryPending = false
        let completionGate = EnhancedModeCompletionGate()
        let finish: (String?) -> Void = { [weak self] error in
            guard completionGate.claim() else { return }
            DispatchQueue.main.async {
                guard let self = self else {
                    completion(generation, error)
                    return
                }
                self.clearRuntimeTransitionStatus(id: progressID)
                if self.enhancedModeGeneration == generation {
                    self.activeEnhancedModeLaunchCompletion = nil
                    if let launchID = self.activeEnhancedModeLaunchID, error != nil {
                        self.enhancedModeLifecycle.finishFailedLaunch(
                            generation: generation,
                            launchID: launchID
                        )
                    } else {
                        self.enhancedModeLifecycle.finishLaunch(generation: generation)
                    }
                }
                completion(generation, error)
            }
        }
        activeEnhancedModeLaunchCompletion = finish
        attemptEnableEnhancedMode(
            attemptsLeft: 1,
            alreadySuspended: false,
            generation: generation,
            completion: finish
        )
    }

    private func scheduleEnhancedModePostToggleRefresh() {
        pendingEnhancedModeRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.syncConfig()
            self.resetStreamApi()
            MenuItemFactory.refreshExistingMenuItems()
        }
        pendingEnhancedModeRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func attemptEnableEnhancedMode(
        attemptsLeft: Int,
        alreadySuspended initialSuspended: Bool,
        generation: UInt64,
        completion: @escaping (String?) -> Void,
        resumeGate providedResumeGate: EnhancedModeCoreResumeGate? = nil
    ) {
        guard generation == enhancedModeGeneration, !isTerminating else {
            completion("Enhanced Mode launch cancelled: lifecycle changed")
            return
        }
        let resumeGate = providedResumeGate ?? EnhancedModeCoreResumeGate()
        let launchID = enhancedModeLifecycle.beginLaunchAttempt()
        if let ownershipBlock = enhancedModeOwnershipBlock {
            reconcileUncertainEnhancedCoreOwnership(ownershipBlock) { [weak self] error in
                guard let self = self,
                      generation == self.enhancedModeGeneration,
                      self.activeEnhancedModeLaunchID == launchID,
                      !self.isTerminating else { return }
                guard let error else {
                    self.attemptEnableEnhancedMode(
                        attemptsLeft: attemptsLeft,
                        alreadySuspended: initialSuspended,
                        generation: generation,
                        completion: completion,
                        resumeGate: resumeGate
                    )
                    return
                }
                completion("Existing external core ownership is still blocked: \(error)")
            }
            return
        }
        let tempConfigPath = kConfigFolderPath + ".enhanced_config.\(launchID.uuidString).yaml"
        let sourceSnapshotPath = kConfigFolderPath + ".source_config.\(launchID.uuidString).yaml"
        let launchRuntimeConfigPath = kConfigFolderPath + ".runtime_config.\(launchID.uuidString).yaml"
        let selectedConfigName = ConfigManager.selectConfigName
        let lockSettings = claudeLockChange?.runtimeSettings
        let useCustomConfig = Settings.enhancedModeUseCustomConfig
        let recoverySelections = automaticRecoverySelections
        let preferredData = lastConfirmedEnhancedData
        let preferredRoot = preferredData.flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { (try? Yams.load(yaml: $0)) as? [String: Any] }
        let preferredPlan = preferredRoot.flatMap {
            RuntimeConfigReadbackPolicy.portPlan(config: $0, apiPort: lastConfirmedEnhancedAPIPort ?? 0, owned: false)
        } ?? RuntimeConfigReadbackPolicy.startupPortPreference(
            UserDefaults.standard.dictionary(forKey: "ClashFX.ConfirmedEnhancedPorts")
        )
        let preferredPlanJSON = preferredPlan.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let preparedMode = lockSettings?.mode ?? desiredOutboundMode ?? ConfigManager.selectOutBoundMode
        let fallbackPort = Int(Settings.proxyPort)
        let tunMTU = Settings.tunMTU
        let tunDevice = Settings.tunInterfaceName
        let bypassChinese = Settings.bypassChineseApps
        let preparationDeadline = ProcessInfo.processInfo.systemUptime + Self.enhancedModeConfigPreparationTimeout
        let cleanupSourceSnapshot = {
            try? FileManager.default.removeItem(atPath: sourceSnapshotPath)
        }
        let cleanupPreparationFiles = {
            cleanupSourceSnapshot()
            for item in [launchRuntimeConfigPath, tempConfigPath] {
                try? FileManager.default.removeItem(atPath: item)
            }
        }
        let preparationSettlement = ManagedOperationSettlement<EnhancedModeConfigPreparationResult> { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else {
                    cleanupPreparationFiles()
                    return
                }
                if self.activeEnhancedModeConfigPreparation?.launchID == launchID {
                    self.activeEnhancedModeConfigPreparation = nil
                }
                guard generation == self.enhancedModeGeneration,
                      self.activeEnhancedModeLaunchID == launchID,
                      !self.isTerminating else {
                    cleanupPreparationFiles()
                    completion("Enhanced Mode launch cancelled: lifecycle changed")
                    return
                }
                guard ProcessInfo.processInfo.systemUptime < preparationDeadline else {
                    cleanupPreparationFiles()
                    let resumeError = self.resumeEnhancedModeCallbacksIfNeeded(
                        alreadySuspended: initialSuspended,
                        resumeGate: resumeGate
                    )
                    completion(self.combiningFailure(
                        NSLocalizedString("Enhanced Mode config preparation timed out", comment: ""),
                        resumeError: resumeError
                    ))
                    return
                }

                switch result {
                case let .failed(error):
                    cleanupPreparationFiles()
                    let resumeError = self.resumeEnhancedModeCallbacksIfNeeded(
                        alreadySuspended: initialSuspended,
                        resumeGate: resumeGate
                    )
                    completion(self.combiningFailure(error, resumeError: resumeError))
                case let .prepared(prepared):
                    // Structural, endpoint and isolated semantic validation are
                    // complete before the current core releases any listener.
                    if !initialSuspended {
                        clashPauseCallbacks()
                        clashSuspendCore()
                    }
                    self.enhancedModeReadinessLock.lock()
                    self.enhancedModeLastMissingProxyPorts = []
                    self.enhancedModeReadinessLock.unlock()
                    self.finishEnhancedModeLaunchPreparation(result: prepared.launchInfo,
                                                             configPath: prepared.launchPath, attemptsLeft: attemptsLeft, alreadySuspended: true,
                                                             generation: generation, launchID: launchID, completion: completion, resumeGate: resumeGate)
                }
            }
        }
        activeEnhancedModeConfigPreparation = (launchID, preparationSettlement)
        preparationSettlement.scheduleTimeout(
            after: Self.enhancedModeConfigPreparationTimeout,
            queue: DispatchQueue.global(qos: .utility)
        ) {
            .failed(NSLocalizedString("Enhanced Mode config preparation timed out", comment: ""))
        }
        let configPathCallbackGate = EnhancedModeCompletionGate()

        ConfigManager.getConfigPath(configName: selectedConfigName) { selectedConfigPath in
            guard !preparationSettlement.isSettled, configPathCallbackGate.claim() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self,
                      generation == self.enhancedModeGeneration,
                      self.activeEnhancedModeLaunchID == launchID,
                      !self.isTerminating else {
                    cleanupPreparationFiles()
                    _ = preparationSettlement.finish(.failed("Enhanced Mode launch cancelled: lifecycle changed"))
                    return
                }
                guard !preparationSettlement.isSettled else { return }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self = self,
                          !preparationSettlement.isSettled else { return }
                    do {
                        let sourceData = try Data(contentsOf: URL(fileURLWithPath: selectedConfigPath))
                        guard let sourceYAML = String(data: sourceData, encoding: .utf8) else {
                            throw NSError(
                                domain: "ClashFX.EnhancedModePreparation",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "The active configuration is not valid UTF-8 YAML."]
                            )
                        }
                        guard let _ = try Yams.load(yaml: sourceYAML) as? [String: Any] else {
                            throw NSError(
                                domain: "ClashFX.EnhancedModePreparation",
                                code: 2,
                                userInfo: [NSLocalizedDescriptionKey: "The active configuration is not a valid YAML dictionary."]
                            )
                        }
                        try sourceData.write(to: URL(fileURLWithPath: sourceSnapshotPath), options: .atomic)
                        guard !preparationSettlement.isSettled else {
                            cleanupPreparationFiles()
                            return
                        }

                        let runtimePatch = self.writeRuntimePatchedConfigIfNeeded(
                            for: selectedConfigName,
                            sourcePath: sourceSnapshotPath,
                            includeRulePatch: false,
                            outputPath: launchRuntimeConfigPath,
                            lockSettings: lockSettings
                        )
                        if let error = runtimePatch.error {
                            if !preparationSettlement.finish(.failed(error)) {
                                cleanupPreparationFiles()
                            }
                            return
                        }
                        let patchedPath = runtimePatch.path ?? sourceSnapshotPath
                        var runtimeData = try Data(contentsOf: URL(fileURLWithPath: patchedPath))
                        guard let runtimeYAML = String(data: runtimeData, encoding: .utf8) else {
                            throw NSError(
                                domain: "ClashFX.EnhancedModePreparation",
                                code: 3,
                                userInfo: [NSLocalizedDescriptionKey: "The prepared runtime configuration is not valid UTF-8 YAML."]
                            )
                        }
                        guard var runtimeRoot = try Yams.load(yaml: runtimeYAML) as? [String: Any] else {
                            throw NSError(
                                domain: "ClashFX.EnhancedModePreparation",
                                code: 4,
                                userInfo: [NSLocalizedDescriptionKey: "The prepared runtime configuration is not a valid YAML dictionary."]
                            )
                        }
                        runtimeRoot = RuntimeConfigReadbackPolicy.preservingImplicitPorts(in: runtimeRoot,
                                                                                          confirmed: preferredRoot, fallback: fallbackPort)
                        runtimeRoot["mode"] = preparedMode.rawValue
                        runtimeData = try Data(Yams.dump(object: runtimeRoot).utf8)
                        try runtimeData.write(to: URL(fileURLWithPath: launchRuntimeConfigPath), options: .atomic)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: launchRuntimeConfigPath)
                        // verifyClashConfig calls Mihomo ParseRawConfig, which
                        // temporarily changes core-wide configuration and may
                        // load geodata while parsing rules. Run full semantic
                        // validation in the isolated -t process below.
                        let proxyPortValidation = Self.validatedEnhancedModeProxyPorts(from: runtimeRoot)
                        if let error = proxyPortValidation.error {
                            if !preparationSettlement.finish(.failed(error)) {
                                cleanupPreparationFiles()
                            }
                            return
                        }
                        guard !preparationSettlement.isSettled else {
                            cleanupPreparationFiles()
                            return
                        }

                        if useCustomConfig {
                            guard (runtimeRoot["tun"] as? [String: Any])?["enable"] as? Bool == true,
                                  (runtimeRoot["dns"] as? [String: Any])?["enable"] as? Bool == true else {
                                throw NSError(domain: "ClashFX.EnhancedModePreparation", code: 7,
                                              userInfo: [NSLocalizedDescriptionKey: "Custom enhanced configuration must enable TUN and DNS"])
                            }
                            try runtimeData.write(to: URL(fileURLWithPath: tempConfigPath), options: .atomic)
                        } else {
                            let generated = clashWriteEnhancedConfigWithPorts(launchRuntimeConfigPath.goStringBuffer(),
                                                                              tempConfigPath.goStringBuffer(),
                                                                              self.mergedTunRouteExcludeList(runtimePatch.routeExcludeEntries).goStringBuffer(),
                                                                              GoUint32(tunMTU), tunDevice.goStringBuffer(), bypassChinese ? 1 : 0,
                                                                              preferredPlanJSON.goStringBuffer())?.toString()
                            guard let generated, !generated.hasPrefix("error:") else {
                                throw NSError(domain: "ClashFX.EnhancedModePreparation", code: 6,
                                              userInfo: [NSLocalizedDescriptionKey: generated ?? "Could not prepare enhanced listener plan"])
                            }
                        }
                        guard !preparationSettlement.isSettled else { cleanupPreparationFiles(); return }
                        // Only our frozen recovery checkpoint may request startup
                        // selection restoration. Strip any subscription-supplied key.
                        let launchData = try Data(contentsOf: URL(fileURLWithPath: tempConfigPath))
                        guard let launchYAML = String(data: launchData, encoding: .utf8),
                              var launchRoot = try Yams.load(yaml: launchYAML) as? [String: Any] else {
                            throw NSError(domain: "ClashFX.AutomaticRecovery", code: 2,
                                          userInfo: [NSLocalizedDescriptionKey: "Cannot freeze the enhanced launch configuration."])
                        }
                        launchRoot.removeValue(forKey: "x-clashfx-recovery-selections")
                        if let recoverySelections {
                            launchRoot["x-clashfx-recovery-selections"] = recoverySelections
                        }
                        try Yams.dump(object: launchRoot).write(toFile: tempConfigPath, atomically: true, encoding: .utf8)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempConfigPath)
                        let launchInfo = self.readCustomEnhancedModeLaunchInfo(configPath: tempConfigPath)
                        guard case let .success(port, _, dnsPort, proxyPorts) = launchInfo else {
                            if case let .failure(error) = launchInfo { _ = preparationSettlement.finish(.failed(error)) }
                            cleanupPreparationFiles(); return
                        }
                        if let error = RuntimeEndpointSet(apiPort: Int(port) ?? 0, dnsPort: dnsPort, proxyPorts: proxyPorts).validationError {
                            _ = preparationSettlement.finish(.failed(error)); cleanupPreparationFiles(); return
                        }
                        let prepared = EnhancedModePreparedConfig(launchPath: tempConfigPath, launchInfo: launchInfo)
                        DispatchQueue.main.async {
                            let isCurrent: () -> Bool = { [weak self] in
                                guard let self else { return false }
                                return !preparationSettlement.isSettled && self.ownsRuntimeControl &&
                                    self.enhancedModeGeneration == generation && self.activeEnhancedModeLaunchID == launchID && !self.isTerminating
                            }
                            guard isCurrent() else { cleanupPreparationFiles(); return }
                            self.validateRuntimeCandidate(file: URL(fileURLWithPath: tempConfigPath), isCurrent: isCurrent) { error in
                                cleanupSourceSnapshot()
                                if let error {
                                    if !preparationSettlement.finish(.failed(error)) { cleanupPreparationFiles() }
                                } else if !preparationSettlement.finish(.prepared(prepared)) {
                                    cleanupPreparationFiles()
                                }
                            }
                        }
                    } catch {
                        if !preparationSettlement.finish(.failed(error.localizedDescription)) {
                            cleanupPreparationFiles()
                        }
                    }
                }
            }
        }
    }

    /// Custom startup keeps its configured addresses and shares Go's endpoint checks.
    private static func validateEnhancedListenerConfig(at path: String) throws {
        let result = clashValidateEnhancedListenerConfig(path.goStringBuffer())?.toString()
        guard result == "" else {
            throw NSError(domain: "ClashFX.EnhancedModePreparation", code: 5,
                          userInfo: [NSLocalizedDescriptionKey:
                              result ?? "Unable to validate Enhanced Mode listener endpoints"])
        }
    }

    /// Reload pins the active port using the same scoped DNS reference rules as startup.
    private static func retargetEnhancedDNSConfig(at path: String, port: Int) throws {
        guard (1 ... 65535).contains(port) else {
            throw NSError(domain: "ClashFX.EnhancedModeReload", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid active Enhanced Mode DNS port"])
        }
        let result = clashRetargetEnhancedDNSConfig(path.goStringBuffer(), Int32(port))?.toString()
        guard result == "" else {
            throw NSError(domain: "ClashFX.EnhancedModeReload", code: 3,
                          userInfo: [NSLocalizedDescriptionKey:
                              result ?? "Unable to retarget Enhanced Mode DNS references"])
        }
    }

    private func readCustomEnhancedModeLaunchInfo(configPath: String) -> EnhancedModeLaunchPreparation {
        do {
            let yaml = try String(contentsOfFile: configPath, encoding: .utf8)
            guard let root = try Yams.load(yaml: yaml) as? [String: Any] else {
                return .failure(NSLocalizedString("Failed to parse enhanced config", comment: ""))
            }
            guard let controller = root["external-controller"] as? String,
                  let port = controller.components(separatedBy: ":").last,
                  !port.isEmpty,
                  Int(port) != nil else {
                return .failure(NSLocalizedString("Custom config must set external-controller", comment: ""))
            }
            guard let dns = root["dns"] as? [String: Any],
                  let dnsListen = dns["listen"] as? String,
                  let dnsPortComponent = dnsListen.split(separator: ":").last,
                  let dnsPort = Int(dnsPortComponent),
                  dnsPort > 0, EnhancedDNSProbeTargetPolicy.host(from: dnsListen) != nil else {
                return .failure(NSLocalizedString("Custom config must set a DNS listen port for Enhanced Mode", comment: ""))
            }
            let proxyPorts = Self.readProxyPorts(from: root)
            guard !proxyPorts.isEmpty else {
                return .failure(NSLocalizedString("Custom config must define at least one proxy port", comment: ""))
            }
            return .success(
                port: port,
                secret: root["secret"] as? String ?? "",
                dnsPort: dnsPort,
                proxyPorts: proxyPorts
            )
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private static func validatedEnhancedModeProxyPorts(from root: [String: Any]) -> (ports: [Int], error: String?) {
        var configured = [String: Int]()
        for key in ["mixed-port", "port", "socks-port"] {
            guard let value = root[key] else { continue }
            let port: Int
            if let string = value as? String, let parsed = Int(string) {
                port = parsed
            } else if let number = value as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID() {
                let numericValue = number.doubleValue
                guard numericValue.isFinite,
                      numericValue.rounded(.towardZero) == numericValue,
                      numericValue >= 0,
                      numericValue <= 65535 else {
                    return ([], "The \(key) value must be an integer from 0 to 65535")
                }
                port = number.intValue
            } else {
                return ([], "The \(key) value must be an integer from 0 to 65535")
            }
            guard (0 ... 65535).contains(port) else {
                return ([], "The \(key) value must be an integer from 0 to 65535")
            }
            configured[key] = port
        }

        let mixedPort = configured["mixed-port"] ?? 0
        let httpPort = configured["port"] ?? 0
        let socksPort = configured["socks-port"] ?? 0
        let candidates: [Int]
        if mixedPort > 0 {
            candidates = [mixedPort, httpPort, socksPort]
        } else if httpPort > 0 {
            candidates = [httpPort, socksPort]
        } else if socksPort > 0 {
            candidates = [socksPort]
        } else {
            candidates = [enhancedModeDefaultProxyPort]
        }

        var seen = Set<Int>()
        return (candidates.filter { $0 > 0 && seen.insert($0).inserted }, nil)
    }

    private func readProxyPorts(configPath: String) -> [Int] {
        guard let yaml = try? String(contentsOfFile: configPath, encoding: .utf8),
              let root = try? Yams.load(yaml: yaml) as? [String: Any] else { return [] }
        return Self.readProxyPorts(from: root)
    }

    private static func readProxyPorts(from root: [String: Any]) -> [Int] {
        var seen = Set<Int>()
        return ["mixed-port", "port", "socks-port"].compactMap { key in
            let value = root[key]
            let port = (value as? NSNumber)?.intValue ??
                (value as? String).flatMap(Int.init) ?? 0
            guard port > 0, seen.insert(port).inserted else { return nil }
            return port
        }
    }

    /// Restore the frozen, previously verified routing graph, not a mutable profile file.
    private func restoreBuiltInRecoveryCheckpoint() -> String? {
        // Resume starts config.yaml in a new core scope. A name from the old
        // scope is not evidence that its profile was restored.
        confirmedRuntimeProfileName = nil
        guard let metadata = clashGetLastSubmittedConfig()?.toString(),
              let root = (try? Yams.load(yaml: metadata)) as? [String: Any],
              let address = root["external-controller"] as? String else {
            if builtInRecoveryCheckpoint != nil {
                fenceFailedBuiltInRecovery()
                return "The resumed core endpoint could not be confirmed for profile recovery"
            }
            return nil
        }
        ConfigManager.shared.apiPort = String(listenPort(from: address))
        ConfigManager.shared.apiSecret = root["secret"] as? String ?? ""
        guard let checkpoint = builtInRecoveryCheckpoint else {
            Logger.log("[Runtime Checkpoint] stage=resume baseline_kind=startup profile_confirmed=false")
            return nil
        }
        guard let text = String(data: checkpoint, encoding: .utf8),
              var restored = (try? Yams.load(yaml: text)) as? [String: Any] else {
            fenceFailedBuiltInRecovery()
            return "The built-in recovery checkpoint could not be decoded"
        }
        // The bridge pins IPv6 to the fresh run/resume session. A checkpoint
        // from before Enhanced Mode may carry the previous preference.
        restored = RuntimeConfigReadbackPolicy.preservingBuiltInSessionIPv6(in: restored, confirmed: root)
        restored["external-controller"] = address
        restored["secret"] = ConfigManager.shared.apiSecret
        let temporary = URL(fileURLWithPath: kConfigFolderPath).appendingPathComponent(".runtime-recovery-\(UUID().uuidString).yaml")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try Yams.dump(object: restored).write(to: temporary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            let apply = clashUpdateConfig(temporary.path.goStringBuffer())?.toString()
            guard apply == "success" else {
                let reason = RuntimeConfigApplyDiagnostics.displayReason(apply ?? "No response from the core during checkpoint restore")
                Logger.log("[Runtime Checkpoint] stage=resume_apply outcome=failed reason=\(reason)", level: .error)
                fenceFailedBuiltInRecovery()
                return "The previous built-in configuration could not be restored: \(reason)"
            }
            guard let live = clashGetConfigs()?.toString().data(using: .utf8),
                  let actual = (try? JSONSerialization.jsonObject(with: live)) as? [String: Any],
                  RuntimeConfigReadbackPolicy.readbackError(expected: restored, actual: actual) == nil else {
                fenceFailedBuiltInRecovery()
                return "The previous built-in configuration could not be restored and verified"
            }
            confirmedRuntimeProfileName = builtInRecoveryProfileName
            let kind = RuntimeConfigBaselineKind(confirmedProfile: confirmedRuntimeProfileName)
            Logger.log("[Runtime Checkpoint] stage=resume_verified baseline_kind=\(kind.rawValue)")
        } catch {
            fenceFailedBuiltInRecovery()
            return "The built-in recovery checkpoint could not be prepared"
        }
        return nil
    }

    private func fenceFailedBuiltInRecovery() {
        RuntimeConfigRecoveryFailureController.fence(
            suspendCore: { clashSuspendCore() },
            invalidateScope: {
                ApiRequest.cancelRuntimeConfigOperations()
                self.runtimeConfigTransactions.invalidate()
                self.runtimeCoreSessionID = UUID()
                self.isCoreConfigSnapshotVerified = false
                self.confirmedRuntimeProfileName = nil
            },
            reportStopped: {
                ConfigManager.shared.isRunning = false
                self.isBuiltInCoreResumeRetryAvailable = true
                self.refreshStatusItemViewStatus()
            }
        )
    }

    private func retryAutomaticRecoveryIfNeeded() -> Bool {
        guard automaticRecoverySelections != nil || automaticRecoveryNeedsRetry else { return false }
        // A reload queued during the failed attempt must not make the retry
        // wait behind a selection fence that only this retry can release.
        cancelDeferredConfigUpdate(reason: "Deferred reload cancelled for explicit automatic recovery retry.")
        // Uncertain ownership may still report isRunning=true. The retained
        // checkpoint always means retry, never the ordinary disable action.
        restartEnhancedModeAfterWake(attemptsLeft: Self.wakeEnhancedModeRestartMaxAttempts)
        return true
    }

    private func deferAutomaticRecoveryForModeQueue(
        _ operation: @escaping () -> Void, timeout: TimeInterval = 20
    ) -> Bool {
        guard isOutboundModeChangeInFlight || !outboundModeChangeQueue.isEmpty else { return false }
        guard deferredAutomaticRecoveryID == nil else { return true }
        let id = UUID()
        deferredAutomaticRecoveryID = id
        let generation = enhancedModeGeneration
        let configName = ConfigManager.selectConfigName
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        Logger.log("[Automatic Recovery] id=\(id) stage=request outcome=accepted code=mode-queue-wait generation=\(generation)")
        func poll() {
            guard deferredAutomaticRecoveryID == id else { return }
            guard !isTerminating, !isRestarting, ownsRuntimeControl,
                  enhancedModeGeneration == generation, ConfigManager.selectConfigName == configName else {
                deferredAutomaticRecoveryID = nil
                Logger.log("[Automatic Recovery] id=\(id) stage=cancelled code=explicit-scope-change")
                return
            }
            if !isOutboundModeChangeInFlight, outboundModeChangeQueue.isEmpty {
                deferredAutomaticRecoveryID = nil
                Logger.log("[Automatic Recovery] id=\(id) stage=request outcome=verified code=mode-queue-drained")
                operation()
                return
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                deferredAutomaticRecoveryID = nil
                enhancedModeRuntimeHealthSummary = "recovery blocked: outbound mode acknowledgement timed out"
                automaticRecoveryNeedsRetry = true
                enhancedModeMenuItem.isEnabled = true
                enhancedModeMenuItem.state = .mixed
                Logger.log("[Automatic Recovery] id=\(id) stage=request outcome=blocked code=mode-queue-timeout", level: .error)
                NSUserNotificationCenter.default.post(title: "ClashFX recovery paused",
                                                      info: "An outbound mode change did not finish. Automatic recovery was paused; retry Enhanced Mode after checking the core.")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
        return true
    }

    private func automaticRecoveryConfigurationReloadError() -> String? {
        guard automaticRecoverySelections != nil || automaticRecoveryNeedsRetry,
              !isWakeEnhancedModeRestarting else { return nil }
        return "Automatic recovery has not verified its proxy selections. Retry Enhanced Mode recovery before reloading configuration."
    }

    private func verifyAutomaticRecoverySelections(port: String, secret: String,
                                                   generation: UInt64, launchID: UUID, completion: @escaping (String?) -> Void) {
        guard let records = automaticRecoverySelections else { completion(nil); return }
        let context = ApiRequest.RuntimeConfigContext(direct: false, apiURL: "http://127.0.0.1:\(port)", secret: secret)
        ApiRequest.readRuntimeProxySnapshot(context: context, requireCurrentContext: false) { [weak self] data, _ in
            guard let self, self.enhancedModeGeneration == generation,
                  self.activeEnhancedModeLaunchID == launchID, !self.isTerminating,
                  self.automaticRecoveryConfigName == ConfigManager.selectConfigName else { return }
            guard let snapshot = RuntimeProxySelectionPolicy(data: data), snapshot.confirms(records) else {
                completion("Recovered core did not confirm every protected proxy selection.")
                return
            }
            Logger.log("[Automatic Recovery] id=\(self.automaticRecoveryID?.uuidString ?? "unknown") stage=readback verified launch=\(launchID) groups=\(records.count)")
            completion(nil)
        }
    }

    private func checkedResumeBuiltInCore() -> String? {
        guard automaticRecoverySelections == nil, !automaticRecoveryNeedsRetry else {
            return "Automatic recovery is isolated until its proxy selections are verified; built-in fallback blocked"
        }
        guard enhancedModeOwnershipBlock == nil else {
            return "Cannot resume the built-in core while external ownership is uncertain"
        }
        confirmedRuntimeProfileName = nil
        guard let responsePointer = clashResumeCore() else {
            ConfigManager.shared.isRunning = false
            isBuiltInCoreResumeRetryAvailable = true
            refreshStatusItemViewStatus()
            Logger.log("Built-in core resume failed: no result from core bridge", level: .error)
            return "No result from built-in core resume"
        }
        let response = String(cString: responsePointer)
        defer { Darwin.free(UnsafeMutableRawPointer(responsePointer)) }
        guard response == "success" else {
            let detail = response.hasPrefix("error:")
                ? String(response.dropFirst("error:".count))
                : response
            let reason = RuntimeConfigApplyDiagnostics.sanitize(detail)
            ConfigManager.shared.isRunning = false
            isBuiltInCoreResumeRetryAvailable = true
            refreshStatusItemViewStatus()
            Logger.log("Built-in core resume failed: \(reason)", level: .error)
            return reason.isEmpty ? "Built-in core resume failed" : reason
        }
        ApiRequest.cancelRuntimeConfigOperations()
        runtimeConfigTransactions.invalidate()
        runtimeCoreSessionID = UUID()
        isCoreConfigSnapshotVerified = false
        if let restoreError = restoreBuiltInRecoveryCheckpoint() { return restoreError }
        guard confirmedRuntimeProfileName != nil else {
            Logger.log("[Runtime Checkpoint] stage=resume outcome=fenced baseline_kind=startup reason=no_verified_profile", level: .error)
            fenceFailedBuiltInRecovery()
            return "The built-in core has no verified profile to recover; the startup configuration was stopped"
        }
        ConfigManager.shared.isEnhancedModeActive = false
        ConfigManager.shared.isRunning = true
        isBuiltInCoreResumeRetryAvailable = false
        refreshStatusItemViewStatus()
        return nil
    }

    private func resumeEnhancedModeCallbacksIfNeeded(
        alreadySuspended: Bool,
        resumeGate: EnhancedModeCoreResumeGate? = nil
    ) -> String? {
        guard alreadySuspended else { return nil }
        let resume = { [self] () -> String? in
            guard let error = checkedResumeBuiltInCore() else {
                clashResumeCallbacks()
                return nil
            }
            return error
        }
        if let resumeGate { return resumeGate.resume(resume) }
        return resume()
    }

    private func combiningFailure(_ primary: String, resumeError: String?) -> String {
        guard let resumeError else { return primary }
        return "\(primary); built-in core recovery also failed: \(resumeError)"
    }

    private func installEnhancedModeOwnershipBlock(
        requestID: UUID,
        generation: UInt64,
        launchID: UUID,
        configPath: String
    ) -> EnhancedModeOwnershipBlock {
        if let existing = enhancedModeOwnershipBlock {
            return existing
        }
        let block = EnhancedModeOwnershipBlock(
            requestID: requestID,
            generation: generation,
            launchID: launchID,
            configPath: configPath,
            helperLaunchID: nil
        )
        enhancedModeOwnershipBlock = block
        enhancedModeRuntimeHealthSummary = "external core ownership is unconfirmed; retry will verify status"
        return block
    }

    private func clearEnhancedModeOwnershipBlock(requestID: UUID) {
        guard enhancedModeOwnershipBlock?.requestID == requestID else { return }
        let launchID = enhancedModeOwnershipBlock?.launchID
        enhancedModeOwnershipBlock = nil
        isEnhancedModeOwnershipCleanupInFlight = false
        if activeEnhancedModeClientLaunchID == launchID {
            activeEnhancedModeClientLaunchID = nil
            activeEnhancedModeConfigPath = nil
        }
    }

    private func noteEnhancedModeOwnershipBlocked(
        _ block: EnhancedModeOwnershipBlock,
        error: String
    ) {
        guard enhancedModeOwnershipBlock?.requestID == block.requestID else { return }
        isEnhancedModeOwnershipCleanupInFlight = false
        ConfigManager.shared.isRunning = false
        refreshStatusItemViewStatus()
        enhancedModeRuntimeHealthSummary = "external core ownership blocked; retry available: \(error)"
        Logger.log(
            "Enhanced Mode ownership remains blocked for config \(block.configPath): \(error)",
            level: .error
        )
    }

    @discardableResult
    private func blockActiveEnhancedModeOwnership(
        generation: UInt64,
        reason: String
    ) -> EnhancedModeOwnershipBlock? {
        guard let launchID = activeEnhancedModeClientLaunchID,
              let configPath = activeEnhancedModeConfigPath else { return nil }
        let block = installEnhancedModeOwnershipBlock(
            requestID: UUID(),
            generation: generation,
            launchID: launchID,
            configPath: configPath
        )
        noteEnhancedModeOwnershipBlocked(block, error: reason)
        return block
    }

    private func stopExternalCoreBounded(
        timeout: TimeInterval? = nil,
        isCurrent: @escaping () -> Bool,
        completion: @escaping (String?) -> Void
    ) {
        let requestDeadline = Date().addingTimeInterval(
            timeout ?? AppDelegate.enhancedModeHelperRequestTimeout
        )
        let settlement = ManagedOperationSettlement<String?> { error in
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                completion(error)
            }
        }
        guard let helper = PrivilegedHelperManager.shared.helper(failture: {
            _ = settlement.finish("Helper XPC request failed while stopping core")
        }) else {
            _ = settlement.finish("Helper not available while stopping core")
            return
        }
        settlement.scheduleTimeout(
            after: max(0, requestDeadline.timeIntervalSinceNow),
            outcome: { "Timed out while stopping external core" }
        )
        helper.stopMihomoCore { error in
            _ = settlement.finish(error)
        }
    }

    private func reconcileUncertainEnhancedCoreOwnership(
        _ block: EnhancedModeOwnershipBlock,
        allowTerminating: Bool = false,
        completion: @escaping (String?) -> Void
    ) {
        guard enhancedModeOwnershipBlock?.requestID == block.requestID else {
            completion("ownership request was superseded")
            return
        }
        guard !isEnhancedModeOwnershipCleanupInFlight else {
            completion("ownership verification is already in progress")
            return
        }
        isEnhancedModeOwnershipCleanupInFlight = true

        let requestDeadline = Date().addingTimeInterval(Self.enhancedModeHelperRequestTimeout)
        let settlement = ManagedOperationSettlement<EnhancedModeOwnershipStatusResult> { [weak self] result in
            DispatchQueue.main.async {
                guard let self,
                      self.enhancedModeOwnershipBlock?.requestID == block.requestID else { return }
                switch result {
                case let .unavailable(error):
                    self.noteEnhancedModeOwnershipBlocked(block, error: error)
                    completion(error)
                case let .status(running, configPath, helperLaunchID):
                    if running {
                        guard EnhancedModeOwnershipPolicy.matchesExpectedLaunch(
                            running: running,
                            observedConfigPath: configPath,
                            observedLaunchID: helperLaunchID,
                            expectedConfigPath: block.configPath,
                            expectedLaunchID: block.helperLaunchID
                        ), let helperLaunchID else {
                            let error = "helper reports a different or unidentified core"
                            self.noteEnhancedModeOwnershipBlocked(block, error: error)
                            completion(error)
                            return
                        }
                        var updatedBlock = block
                        updatedBlock.helperLaunchID = helperLaunchID
                        self.enhancedModeOwnershipBlock = updatedBlock
                    }

                    // The helper serializes lifecycle requests. Even a status
                    // reply saying not-running is followed by stop as a fence
                    // behind the timed-out start request before isolation clears.
                    self.stopExternalCoreBounded(
                        isCurrent: {
                            self.enhancedModeOwnershipBlock?.requestID == block.requestID &&
                                (allowTerminating || !self.isTerminating)
                        }
                    ) { stopError in
                        guard self.enhancedModeOwnershipBlock?.requestID == block.requestID else { return }
                        guard let stopError else {
                            self.clearEnhancedModeOwnershipBlock(requestID: block.requestID)
                            completion(nil)
                            return
                        }
                        self.noteEnhancedModeOwnershipBlocked(block, error: stopError)
                        completion(stopError)
                    }
                }
            }
        }
        guard let helper = PrivilegedHelperManager.shared.helper(failture: {
            _ = settlement.finish(.unavailable("Helper XPC failed during ownership verification"))
        }) else {
            _ = settlement.finish(.unavailable("Helper not available for ownership verification"))
            return
        }
        settlement.scheduleTimeout(
            after: max(0, requestDeadline.timeIntervalSinceNow),
            outcome: { .unavailable("Timed out verifying external core ownership") }
        )
        let invocation: Void? = helper.getMihomoCoreStatus? { optionalStatus in
            guard let status = optionalStatus,
                  let running = (status["running"] as? NSNumber)?.boolValue else {
                _ = settlement.finish(.unavailable("Helper returned no usable core status"))
                return
            }
            _ = settlement.finish(.status(
                running: running,
                configPath: status["configPath"] as? String,
                launchID: status["launchID"] as? String
            ))
        }
        if invocation == nil {
            _ = settlement.finish(.unavailable("Installed helper does not expose core ownership status"))
        }
    }

    private func handleFailedEnhancedModeStart(
        error: String,
        attemptsLeft: Int,
        generation: UInt64,
        launchID: UUID,
        configPath: String,
        requestID: UUID,
        completion: @escaping (String?) -> Void,
        resumeGate: EnhancedModeCoreResumeGate
    ) {
        let block = installEnhancedModeOwnershipBlock(
            requestID: requestID,
            generation: generation,
            launchID: launchID,
            configPath: configPath
        )
        reconcileUncertainEnhancedCoreOwnership(block) { [weak self] stopError in
            guard let self,
                  generation == self.enhancedModeGeneration,
                  self.activeEnhancedModeLaunchID == launchID,
                  !self.isTerminating else { return }
            guard let stopError else {
                if attemptsLeft > 0, !Settings.enhancedModeUseCustomConfig {
                    Logger.log(
                        "External core start failed after confirmed cleanup (\(error)); retrying",
                        level: .warning
                    )
                    self.attemptEnableEnhancedMode(
                        attemptsLeft: attemptsLeft - 1,
                        alreadySuspended: true,
                        generation: generation,
                        completion: completion,
                        resumeGate: resumeGate
                    )
                    return
                }
                let resumeError = self.resumeEnhancedModeCallbacksIfNeeded(
                    alreadySuspended: true,
                    resumeGate: resumeGate
                )
                completion(self.combiningFailure(error, resumeError: resumeError))
                return
            }
            self.noteEnhancedModeOwnershipBlocked(block, error: stopError)
            completion(
                "\(error); external core ownership remains blocked until stop is confirmed: \(stopError)"
            )
        }
    }

    private func handleLateEnhancedModeStartSuccess(
        generation: UInt64,
        launchID: UUID,
        configPath: String,
        requestID: UUID
    ) {
        guard let block = enhancedModeOwnershipBlock,
              block.requestID == requestID,
              block.generation == generation,
              block.launchID == launchID,
              block.configPath == configPath,
              !isTerminating else { return }
        Logger.log(
            "Late Enhanced Mode start reply arrived; verifying its config and helper launch before cleanup",
            level: .warning
        )
        reconcileUncertainEnhancedCoreOwnership(block) { [weak self] error in
            guard let self else { return }
            if let error {
                Logger.log("Late Enhanced Mode start remains blocked: \(error)", level: .error)
            } else {
                Logger.log("Late Enhanced Mode start was stopped after ownership verification", level: .warning)
            }
        }
    }

    private func finishEnhancedModeLaunchPreparation(
        result: EnhancedModeLaunchPreparation,
        configPath: String,
        attemptsLeft: Int,
        alreadySuspended: Bool,
        generation: UInt64,
        launchID: UUID,
        completion: @escaping (String?) -> Void,
        resumeGate: EnhancedModeCoreResumeGate
    ) {
        guard generation == enhancedModeGeneration,
              activeEnhancedModeLaunchID == launchID,
              !isTerminating else {
            completion("Enhanced Mode launch cancelled: lifecycle changed")
            return
        }
        guard case let .success(port, secret, dnsPort, proxyPorts) = result else {
            if case let .failure(error) = result {
                completion(combiningFailure(
                    error,
                    resumeError: resumeEnhancedModeCallbacksIfNeeded(
                        alreadySuspended: alreadySuspended,
                        resumeGate: resumeGate
                    )
                ))
            }
            return
        }
        let endpoints = RuntimeEndpointSet(apiPort: Int(port) ?? 0, dnsPort: dnsPort, proxyPorts: proxyPorts)
        if let error = endpoints.validationError {
            completion(combiningFailure(error, resumeError: resumeEnhancedModeCallbacksIfNeeded(
                alreadySuspended: alreadySuspended,
                resumeGate: resumeGate
            )))
            return
        }
        expectedEnhancedDNSPort = dnsPort

        guard let binaryPath = Bundle.main.path(forResource: "mihomo_core", ofType: nil) else {
            let error = NSLocalizedString("mihomo_core not found", comment: "")
            completion(combiningFailure(
                error,
                resumeError: resumeEnhancedModeCallbacksIfNeeded(
                    alreadySuspended: alreadySuspended,
                    resumeGate: resumeGate
                )
            ))
            return
        }

        if !alreadySuspended {
            clashPauseCallbacks()
            clashSuspendCore()
        }

        let requestDeadline = Date().addingTimeInterval(Self.enhancedModeHelperRequestTimeout)
        let requestID = UUID()
        let startSettlement = ManagedOperationSettlement<EnhancedModeStartRequestResult> { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard generation == self.enhancedModeGeneration,
                      self.activeEnhancedModeLaunchID == launchID,
                      !self.isTerminating else { return }

                switch result {
                case .reply(nil):
                    self.logExternalCoreLaunchStatus()
                    let launchContext = EnhancedModeLaunchContext(
                        generation: generation,
                        launchID: launchID,
                        apiPort: port,
                        secret: secret,
                        dnsPort: self.expectedEnhancedDNSPort,
                        dnsHost: self.enhancedDNSProbeHost(configPath: configPath),
                        proxyPorts: proxyPorts,
                        configPath: configPath,
                        deadline: Date().addingTimeInterval(25)
                    )
                    self.waitForExternalCore(context: launchContext) { success in
                        guard generation == self.enhancedModeGeneration,
                              self.activeEnhancedModeLaunchID == launchID,
                              !self.isTerminating else { return }
                        if success {
                            let finishLaunch = {
                                ConfigManager.shared.apiPort = port
                                ConfigManager.shared.apiSecret = secret
                                ConfigManager.shared.isEnhancedModeActive = true
                                ConfigManager.shared.isRunning = true
                                self.refreshStatusItemViewStatus()
                                clashResumeCallbacks()
                                if Settings.enhancedModeUseCustomConfig {
                                    Logger.log("Enhanced Mode started with custom config as-is; applying TUN checks and system DNS override")
                                } else {
                                    Logger.log("Enhanced Mode started with generated enhanced config")
                                }
                                self.overrideDNSForTun(generation: generation, launchID: launchID) { dnsError in
                                    guard generation == self.enhancedModeGeneration,
                                          self.activeEnhancedModeLaunchID == launchID,
                                          !self.isTerminating else { return }
                                    if let dnsError {
                                        self.rollbackEnhancedModeDNSFailure(error: dnsError, generation: generation,
                                                                            launchID: launchID, completion: completion,
                                                                            resumeGate: resumeGate)
                                        return
                                    }
                                    self.verifySystemDNSTakeover(generation: generation, launchID: launchID) { takeoverError in
                                        guard generation == self.enhancedModeGeneration,
                                              self.activeEnhancedModeLaunchID == launchID, !self.isTerminating else { return }
                                        if let takeoverError {
                                            self.rollbackEnhancedModeDNSFailure(error: takeoverError, generation: generation,
                                                                                launchID: launchID, completion: completion,
                                                                                resumeGate: resumeGate)
                                            return
                                        }
                                        Logger.log("Runtime listeners verified for launch \(launchID): API=127.0.0.1:\(endpoints.apiPort), DNS=\(launchContext.dnsHost):\(endpoints.dnsPort) TCP/UDP, proxy=\(endpoints.proxyPorts)")
                                        // A verified new launch supersedes startup recovery;
                                        // an old retry must never clean up this live core.
                                        self.didCompleteStaleEnhancedCoreCleanup = true
                                        self.startupCoreRecovery.cancel()
                                        self.startupCoreHandoffRetryAvailable = false
                                        self.startupHelperRecoveryDisposable?.dispose()
                                        self.startupHelperRecoveryDisposable = nil
                                        self.verifyTunStatus(port: port, secret: secret, generation: generation, launchID: launchID)
                                        self.restoreSelectedOutboundModeAfterCoreChange {
                                            guard generation == self.enhancedModeGeneration,
                                                  self.activeEnhancedModeLaunchID == launchID,
                                                  !self.isTerminating else { return }
                                            self.confirmEnhancedRuntimeConfiguration(at: configPath) { checkpointError in
                                                guard generation == self.enhancedModeGeneration,
                                                      self.activeEnhancedModeLaunchID == launchID, !self.isTerminating else { return }
                                                if let checkpointError {
                                                    self.rollbackEnhancedModeDNSFailure(error: checkpointError, generation: generation,
                                                                                        launchID: launchID, completion: completion, resumeGate: resumeGate)
                                                } else {
                                                    self.clearEnhancedModeOwnershipBlock(requestID: requestID)
                                                    completion(nil)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            self.verifyAutomaticRecoverySelections(port: port, secret: secret,
                                                                   generation: generation, launchID: launchID) { selectionError in
                                guard generation == self.enhancedModeGeneration,
                                      self.activeEnhancedModeLaunchID == launchID, !self.isTerminating else { return }
                                if let selectionError {
                                    Logger.log("[Automatic Recovery] stage=readback outcome=rejected code=selection-mismatch stopping candidate before commit: \(selectionError)", level: .error)
                                    self.rollbackEnhancedModeDNSFailure(error: selectionError, generation: generation,
                                                                        launchID: launchID, completion: completion, resumeGate: resumeGate)
                                } else {
                                    finishLaunch()
                                }
                            }
                        } else {
                            Logger.log("External core failed readiness checks; stopping the current launch before rollback", level: .error)
                            self.enhancedModeReadinessLock.lock()
                            let missingProxyPorts = self.enhancedModeLastMissingProxyPorts
                            self.enhancedModeReadinessLock.unlock()
                            let block = self.installEnhancedModeOwnershipBlock(
                                requestID: requestID,
                                generation: generation,
                                launchID: launchID,
                                configPath: configPath
                            )
                            self.stopExternalCoreBounded(
                                isCurrent: {
                                    generation == self.enhancedModeGeneration &&
                                        self.activeEnhancedModeLaunchID == launchID &&
                                        self.enhancedModeOwnershipBlock?.requestID == block.requestID &&
                                        !self.isTerminating
                                }
                            ) { stopError in
                                guard generation == self.enhancedModeGeneration,
                                      self.activeEnhancedModeLaunchID == launchID,
                                      !self.isTerminating else { return }
                                guard let stopError else {
                                    self.clearEnhancedModeOwnershipBlock(requestID: block.requestID)
                                    ConfigManager.shared.isEnhancedModeActive = false
                                    self.refreshStatusItemViewStatus()
                                    if attemptsLeft > 0, !Settings.enhancedModeUseCustomConfig {
                                        self.prepareHelperForEnhancedModeRetry(
                                            generation: generation,
                                            launchID: launchID
                                        ) { retryPreparationError in
                                            guard generation == self.enhancedModeGeneration,
                                                  self.activeEnhancedModeLaunchID == launchID,
                                                  !self.isTerminating else { return }
                                            guard let retryPreparationError else {
                                                self.attemptEnableEnhancedMode(
                                                    attemptsLeft: attemptsLeft - 1,
                                                    alreadySuspended: true,
                                                    generation: generation,
                                                    completion: completion,
                                                    resumeGate: resumeGate
                                                )
                                                return
                                            }
                                            completion(retryPreparationError)
                                        }
                                        return
                                    }

                                    ConfigManager.shared.isRunning = false
                                    // All failed-launch fallbacks share the same
                                    // one-shot, verified full-profile recovery.
                                    // Never resume callbacks before it succeeds.
                                    let resumeError = self.resumeEnhancedModeCallbacksIfNeeded(
                                        alreadySuspended: true,
                                        resumeGate: resumeGate
                                    )
                                    let coreError = missingProxyPorts.isEmpty
                                        ? NSLocalizedString("Enhanced Mode failed: core not responding", comment: "")
                                        : String(
                                            format: NSLocalizedString(
                                                "The new core did not establish the configured proxy listener(s): %@. Check the core diagnostic log for details.",
                                                comment: "Enhanced Mode startup failure"
                                            ),
                                            "\(missingProxyPorts)"
                                        )
                                    completion(self.combiningFailure(coreError, resumeError: resumeError))
                                    return
                                }
                                self.noteEnhancedModeOwnershipBlocked(block, error: stopError)
                                completion(
                                    "Enhanced Mode startup failed and the external core could not be confirmed stopped; built-in core remains isolated: \(stopError)"
                                )
                            }
                        }
                    }
                case let .reply(error?):
                    self.handleFailedEnhancedModeStart(
                        error: error,
                        attemptsLeft: attemptsLeft,
                        generation: generation,
                        launchID: launchID,
                        configPath: configPath,
                        requestID: requestID,
                        completion: completion,
                        resumeGate: resumeGate
                    )
                case .xpcFailure:
                    self.handleFailedEnhancedModeStart(
                        error: NSLocalizedString("Enhanced Mode helper request failed", comment: ""),
                        attemptsLeft: attemptsLeft,
                        generation: generation,
                        launchID: launchID,
                        configPath: configPath,
                        requestID: requestID,
                        completion: completion,
                        resumeGate: resumeGate
                    )
                case .timedOut:
                    self.handleFailedEnhancedModeStart(
                        error: NSLocalizedString("Enhanced Mode helper request timed out", comment: ""),
                        attemptsLeft: attemptsLeft,
                        generation: generation,
                        launchID: launchID,
                        configPath: configPath,
                        requestID: requestID,
                        completion: completion,
                        resumeGate: resumeGate
                    )
                }
            }
        }

        guard let helper = PrivilegedHelperManager.shared.helper(failture: {
            _ = startSettlement.finish(.xpcFailure)
        }) else {
            completion(combiningFailure(
                NSLocalizedString("Helper not available", comment: ""),
                resumeError: resumeEnhancedModeCallbacksIfNeeded(
                    alreadySuspended: true,
                    resumeGate: resumeGate
                )
            ))
            return
        }

        activeEnhancedModeClientLaunchID = launchID
        activeEnhancedModeConfigPath = configPath
        startSettlement.scheduleTimeout(
            after: max(0, requestDeadline.timeIntervalSinceNow),
            outcome: { .timedOut }
        )
        helper.startMihomoCore(
            withBinaryPath: binaryPath,
            configPath: configPath,
            homeDir: kConfigFolderPath
        ) { [weak self] error in
            let didSettle = startSettlement.finish(.reply(error))
            guard let self else { return }
            if !didSettle, error == nil {
                DispatchQueue.main.async {
                    self.handleLateEnhancedModeStartSuccess(
                        generation: generation,
                        launchID: launchID,
                        configPath: configPath,
                        requestID: requestID
                    )
                }
            }
        }
    }

    private func logExternalCoreLaunchStatus() {
        guard let helper = PrivilegedHelperManager.shared.helper() else {
            Logger.log("Unable to read external core launch status: helper unavailable", level: .warning)
            return
        }
        logExternalCoreLaunchStatus(using: helper)
    }

    private func logExternalCoreLaunchStatus(using helper: ProxyConfigRemoteProcessProtocol) {
        let invocation: Void? = helper.getMihomoCoreStatus? { optionalStatus in
            let status = optionalStatus ?? [:]
            let launchID = status["launchID"] as? String ?? "unknown"
            let pid = (status["pid"] as? NSNumber)?.intValue ?? 0
            let logPath = status["logPath"] as? String ?? "unknown"
            let logBytes = (status["logBytes"] as? NSNumber)?.uint64Value ?? 0
            Logger.log(
                "External core launched: id=\(launchID) pid=\(pid) " +
                    "log=\(logPath) initialBytes=\(logBytes)"
            )
        }
        if invocation == nil {
            Logger.log(
                "Installed helper does not expose external-core launch metadata",
                level: .warning
            )
        }
    }

    private func captureExternalCoreDiagnostic(
        reason: String,
        completion: @escaping () -> Void
    ) {
        guard let helper = PrivilegedHelperManager.shared.helper() else {
            Logger.log(
                "Unable to capture external-core diagnostic: helper unavailable",
                level: .warning
            )
            completion()
            return
        }

        logExternalCoreLaunchStatus(using: helper)
        var didFinish = false
        let finish: () -> Void = {
            guard !didFinish else { return }
            didFinish = true
            completion()
        }
        let invocation: Void? = helper.captureMihomoCoreDiagnostic?(withReason: reason) { result in
            DispatchQueue.main.async {
                if let result, result.hasPrefix("error:") {
                    Logger.log(
                        "External-core diagnostic failed: \(result)",
                        level: .warning
                    )
                } else {
                    Logger.log(
                        "External-core diagnostic saved: \(result ?? "unknown path")",
                        level: .error
                    )
                }
                finish()
            }
        }
        if invocation == nil {
            Logger.log(
                "Installed helper does not support external-core process sampling",
                level: .warning
            )
            finish()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.enhancedModeDiagnosticTimeout) {
            guard !didFinish else { return }
            Logger.log(
                "External-core diagnostic timed out; continuing recovery",
                level: .warning
            )
            finish()
        }
    }

    private func prepareHelperForEnhancedModeRetry(
        generation: UInt64,
        launchID: UUID,
        completion: @escaping (String?) -> Void
    ) {
        guard !didRestartHelperDuringEnhancedLaunch else {
            completion(nil)
            return
        }
        didRestartHelperDuringEnhancedLaunch = true

        let requestDeadline = Date().addingTimeInterval(Self.enhancedModeHelperRequestTimeout)
        let settlement = ManagedOperationSettlement<String?> { [weak self] error in
            DispatchQueue.main.async {
                guard let self,
                      generation == self.enhancedModeGeneration,
                      self.activeEnhancedModeLaunchID == launchID,
                      !self.isTerminating else { return }
                guard let error else {
                    Logger.log("Restarted helper host before retrying the external core", level: .warning)
                    PrivilegedHelperManager.shared.resetConnection()
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.enhancedModeHelperRestartDelay) { [weak self] in
                        guard let self,
                              generation == self.enhancedModeGeneration,
                              self.activeEnhancedModeLaunchID == launchID,
                              !self.isTerminating else { return }
                        completion(nil)
                    }
                    return
                }
                Logger.log("Helper host restart failed: \(error)", level: .warning)
                PrivilegedHelperManager.shared.resetConnection()
                completion(error)
            }
        }
        guard let helper = PrivilegedHelperManager.shared.helper(failture: {
            _ = settlement.finish("Helper XPC failed while restarting helper host")
        }) else {
            completion("Helper not available for bounded restart")
            return
        }
        let invocation: Void? = helper.restartMihomoCoreHost? { error in
            _ = settlement.finish(error)
        }
        guard invocation != nil else {
            Logger.log("Installed helper does not support host restart; confirmed stop is sufficient for retry")
            completion(nil)
            return
        }
        settlement.scheduleTimeout(
            after: max(0, requestDeadline.timeIntervalSinceNow),
            outcome: { "Helper host restart timed out" }
        )
    }

    private func isCurrentEnhancedModeLaunch(_ context: EnhancedModeLaunchContext) -> Bool {
        enhancedModeLifecycle.isCurrentLaunch(context.identity, isTerminating: isTerminating)
    }

    private func waitForExternalCore(
        context: EnhancedModeLaunchContext,
        ready: @escaping (Bool) -> Void
    ) {
        guard isCurrentEnhancedModeLaunch(context) else { ready(false); return }
        let url = URL(string: "http://127.0.0.1:\(context.apiPort)/configs")!
        var request = URLRequest(url: url, timeoutInterval: 2)
        if !context.secret.isEmpty {
            request.setValue("Bearer \(context.secret)", forHTTPHeaderField: "Authorization")
        }
        URLSession.shared.dataTask(with: request) { data, response, _ in
            DispatchQueue.main.async {
                guard self.isCurrentEnhancedModeLaunch(context) else { ready(false); return }
                // mihomo's REST server can answer /configs while listeners are still being created,
                // returning port=0. Require port>0 so the GUI never observes that transient.
                let status = (response as? HTTPURLResponse)?.statusCode
                let api = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let apiReady = status == 200 && api != nil
                let proxyConfigured = ["mixed-port", "port"].contains {
                    ((api?[$0] as? NSNumber)?.intValue ?? 0) > 0
                }
                let tun = api?["tun"] as? [String: Any]
                let tunEnabled = tun?["enable"] as? Bool == true
                let interfaceReady = tunEnabled && self.hasUsableEnhancedTunInterface(expectedDevice: tun?["device"] as? String)
                let summary = "http=\(status ?? -1) api=\(apiReady) proxyConfigured=\(proxyConfigured) " +
                    "tunEnabled=\(tunEnabled) interface=\(interfaceReady)"
                self.completeExternalCoreReadinessProbe(
                    context: context,
                    apiTunInterfaceReady: apiReady && proxyConfigured && interfaceReady,
                    apiSummary: summary,
                    ready: ready
                )
            }
        }.resume()
    }

    private func completeExternalCoreReadinessProbe(
        context: EnhancedModeLaunchContext,
        apiTunInterfaceReady: Bool,
        apiSummary: String,
        ready: @escaping (Bool) -> Void
    ) {
        let readinessHelper = captureCoreReadinessHelper()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { ready(false) }
                return
            }
            let ownership = self.currentCoreOwnsExpectedListeners(context, using: readinessHelper)
            let ownedByCurrentLaunch = ownership == .ready
            let dnsResponses = ownedByCurrentLaunch
                ? self.probeEnhancedDNS(context.dnsPort, host: context.dnsHost)
                : nil
            let dnsReady = EnhancedModeDNSReadinessPolicy.launchProtocolReady(
                ownsCurrentLaunchListeners: ownedByCurrentLaunch,
                udp: dnsResponses?.udp,
                tcp: dnsResponses?.tcp
            )
            DispatchQueue.main.async {
                guard self.isCurrentEnhancedModeLaunch(context) else { ready(false); return }
                if apiTunInterfaceReady && dnsReady {
                    let udp = dnsResponses?.udp
                    let tcp = dnsResponses?.tcp
                    let localAnswerAvailable = [udp, tcp].compactMap { $0 }.contains {
                        EnhancedModeDNSReadinessPolicy.classify(
                            responseCode: $0.responseCode,
                            answerCount: $0.answerCount,
                            hasResponseFlag: $0.hasResponseFlag
                        ) == .answerAvailable
                    }
                    Logger.log(
                        "External core launch \(context.launchID) API + TUN + interface + " +
                            "owned DNS protocol ready on port \(context.dnsPort); " +
                            "localAnswerAvailable=\(localAnswerAvailable) " +
                            "UDP=(\(udp.map { Int($0.responseCode) } ?? -1),\(udp?.answerCount ?? 0)) " +
                            "TCP=(\(tcp.map { Int($0.responseCode) } ?? -1),\(tcp?.answerCount ?? 0))"
                    )
                    self.enhancedModeHealthGraceUntil = Date().addingTimeInterval(
                        Self.enhancedModeHealthGracePeriod
                    )
                    self.consecutiveEnhancedModeHealthFailures = 0
                    self.consecutiveEnhancedModeDataPlaneFailures = 0
                    self.enhancedModeRuntimeHealthSummary =
                        "waiting for post-start data-plane health check"
                    ready(true)
                } else if EnhancedModeLifecyclePolicy.shouldContinueWaiting(
                    deadline: context.deadline,
                    now: Date()
                ) {
                    if apiTunInterfaceReady {
                        let dnsProbe: String
                        switch ownership {
                        case .ready:
                            dnsProbe = "udp=\(dnsResponses?.udp != nil) tcp=\(dnsResponses?.tcp != nil)"
                        case .missingProxyPorts:
                            dnsProbe = "listener set is incomplete"
                        case .notCurrentLaunch:
                            dnsProbe = "status belongs to another launch"
                        case .unknown:
                            dnsProbe = "listener status is unknown; continuing bounded poll"
                        }
                        Logger.log(
                            "External core API/TUN ready but DNS readiness is unconfirmed on port \(context.dnsPort); " +
                                "ownership=\(ownership), dnsProbe=\(dnsProbe)",
                            level: .debug
                        )
                    } else {
                        Logger.log("External core API/TUN/interface is not ready", level: .debug)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self else { ready(false); return }
                        self.waitForExternalCore(context: context, ready: ready)
                    }
                } else {
                    let transports = ownedByCurrentLaunch
                        ? "udp=\(dnsResponses?.udp != nil) tcp=\(dnsResponses?.tcp != nil)"
                        : "dnsProbe=skipped"
                    let details = "\(apiSummary) ownership=\(ownership) dnsPort=\(context.dnsPort) \(transports)"
                    Logger.log("External core listeners not ready after bounded startup deadline: \(details)", level: .error)
                    self.captureExternalCoreDiagnostic(
                        reason: "launch \(context.launchID) controller=\(context.apiPort) \(details)"
                    ) {
                        guard self.isCurrentEnhancedModeLaunch(context) else { ready(false); return }
                        self.waitForExternalCoreFinalCheck(context: context, ready: ready)
                    }
                }
            }
        }
    }

    private func waitForExternalCoreFinalCheck(
        context: EnhancedModeLaunchContext,
        ready: @escaping (Bool) -> Void
    ) {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(context.apiPort)/configs")!,
            timeoutInterval: 3
        )
        if !context.secret.isEmpty {
            request.setValue("Bearer \(context.secret)", forHTTPHeaderField: "Authorization")
        }
        URLSession.shared.dataTask(with: request) { data, response, _ in
            DispatchQueue.main.async {
                guard self.isCurrentEnhancedModeLaunch(context) else { ready(false); return }
                let apiTunInterfaceReady: Bool = {
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          let data,
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          ((json["mixed-port"] as? NSNumber)?.intValue ?? 0) > 0 ||
                          ((json["port"] as? NSNumber)?.intValue ?? 0) > 0,
                          let tun = json["tun"] as? [String: Any],
                          tun["enable"] as? Bool == true,
                          self.hasUsableEnhancedTunInterface(expectedDevice: tun["device"] as? String)
                    else { return false }
                    return true
                }()
                let readinessHelper = self.captureCoreReadinessHelper()
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    guard let self = self else {
                        DispatchQueue.main.async { ready(false) }
                        return
                    }
                    let ownership = self.currentCoreOwnsExpectedListeners(context, using: readinessHelper)
                    let ownsListeners = ownership == .ready
                    let dnsResponses = ownsListeners
                        ? self.probeEnhancedDNS(context.dnsPort, host: context.dnsHost)
                        : nil
                    let dnsReady = EnhancedModeDNSReadinessPolicy.launchProtocolReady(
                        ownsCurrentLaunchListeners: ownsListeners,
                        udp: dnsResponses?.udp,
                        tcp: dnsResponses?.tcp
                    )
                    DispatchQueue.main.async {
                        guard self.isCurrentEnhancedModeLaunch(context) else { ready(false); return }
                        ready(apiTunInterfaceReady && dnsReady)
                    }
                }
            }
        }.resume()
    }

    private func disableEnhancedMode(
        persistDisabledWhenStopped: Bool = false,
        completion: @escaping (UInt64, String?) -> Void
    ) {
        cancelActiveSpeedTest(reason: "core transition", refreshMenu: false)
        let closeToken = enhancedModeLifecycle.beginClose()
        isWakeEnhancedModeRestarting = false
        let generation = closeToken.generation
        let transactionID = closeToken.id
        beginRuntimeTransitionStatus(NSLocalizedString("Stopping Enhanced Mode…", comment: ""), id: transactionID)
        let timeline = HandoffTimeline(transactionID: "\(transactionID)") {
            Logger.log("[Built-in Handoff] \($0)")
        }
        timeline.mark("close_begin")
        let completionGate = EnhancedModeCompletionGate()
        let finish: (String?) -> Void = { error in
            guard completionGate.claim() else { return }
            timeline.mark("close_end", detail: error == nil ? "outcome=complete" : "outcome=failed")
            DispatchQueue.main.async {
                self.clearRuntimeTransitionStatus(id: transactionID)
                self.enhancedModeLifecycle.finishClose(id: transactionID)
                completion(generation, error)
            }
        }
        let isCurrent: () -> Bool = { [weak self] in
            guard let self = self else { return false }
            return self.enhancedModeLifecycle.isCurrentClose(
                generation: generation,
                id: transactionID,
                isTerminating: self.isTerminating
            )
        }
        completeActiveEnhancedModeLaunch("Enhanced Mode launch cancelled: mode is closing")
        cancelConfigUpdateForLifecycle("enhanced mode is closing")
        isEnhancedModeRuntimeRecoveryPending = false
        expectedEnhancedDNSPort = 0
        let proceedAfterStop: (String?) -> Void = { [weak self] stopError in
            timeline.mark("stop_replied", detail: stopError.map { "error=\(RuntimeConfigApplyDiagnostics.sanitize($0))" } ?? "error=none")
            guard let self, isCurrent() else {
                finish("Enhanced Mode close cancelled: lifecycle changed")
                return
            }
            guard let stopError else {
                if let block = self.enhancedModeOwnershipBlock {
                    self.clearEnhancedModeOwnershipBlock(requestID: block.requestID)
                } else {
                    self.activeEnhancedModeClientLaunchID = nil
                    self.activeEnhancedModeConfigPath = nil
                }
                clashPauseCallbacks()
                ConfigManager.shared.isEnhancedModeActive = false
                ConfigManager.shared.isRunning = false
                // A restart during the port wait should resume Local after an
                // explicit close. Internal stop-and-start operations keep
                // their previous preference.
                if persistDisabledWhenStopped {
                    Settings.enhancedMode = false
                    self.enhancedModeMenuItem.state = .mixed
                }
                self.refreshStatusItemViewStatus()
                self.updateRuntimeTransitionStatus(NSLocalizedString("Restoring local core…", comment: ""), id: transactionID)
                // A failed earlier close may have left a live embedded staging
                // listener. Close our own core before checking configured ports;
                // run() then reopens its cache and preserves custom startup options.
                clashSuspendCore()
                let portHandoffDeadline = ProcessInfo.processInfo.systemUptime + RuntimePortHandoffWaiter.defaultTimeout
                timeline.mark("port_wait_begin")
                self.waitForBuiltInProxyPort(deadline: portHandoffDeadline, useStartupOverrides: true,
                                             isCurrent: isCurrent, progressID: transactionID) { portError in
                    timeline.mark("port_wait_end", detail: portError == nil ? "outcome=ready" : "outcome=failed")
                    guard isCurrent() else {
                        finish("Enhanced Mode close cancelled: lifecycle changed")
                        return
                    }
                    if let portError {
                        self.isBuiltInCoreResumeRetryAvailable = true
                        finish(portError)
                        return
                    }
                    timeline.mark("resume_begin")
                    let resumeError = self.startProxy()
                    timeline.mark("resume_end", detail: resumeError == nil ? "outcome=ok" : "outcome=failed")
                    if let resumeError {
                        Logger.log("[Built-in Handoff] stage=resume outcome=failed transaction=\(transactionID) reason=\(RuntimeConfigApplyDiagnostics.sanitize(resumeError))", level: .error)
                        Self.logPortConflictOwner(resumeError)
                        finish(resumeError)
                        return
                    }
                    self.completeBuiltInProfileHandoff(portHandoffDeadline: portHandoffDeadline,
                                                       isCurrent: isCurrent, progressID: transactionID, completion: finish)
                }
                return
            }
            self.blockActiveEnhancedModeOwnership(generation: generation, reason: stopError)
            Logger.log(
                "Enhanced Mode close remains active because external core stop was not confirmed: \(stopError)",
                level: .error
            )
            finish("Could not confirm external core stopped: \(stopError)")
        }

        restoreDNSAfterTun(expectedGeneration: generation) { [weak self] dnsError in
            guard let self, isCurrent() else {
                finish("Enhanced Mode close cancelled: lifecycle changed")
                return
            }
            if let dnsError { finish(dnsError); return }
            timeline.mark("dns_restored")
            timeline.mark("stop_requested", detail: self.enhancedModeOwnershipBlock == nil ? "path=direct" : "path=ownership_reconcile")
            if let block = self.enhancedModeOwnershipBlock {
                self.reconcileUncertainEnhancedCoreOwnership(block, completion: proceedAfterStop)
            } else {
                self.stopExternalCoreBounded(isCurrent: isCurrent, completion: proceedAfterStop)
            }
        }

        // Keep a stable identity token for diagnostics and ensure a distinct
        // close transaction cannot accidentally share a completion closure.
        Logger.log("Enhanced Mode close transaction \(transactionID) generation=\(generation)")
    }

    /// A bootstrap core is a staging state, never a successful return to Local.
    /// Both the initial close and its retry keep callbacks paused until a full
    /// profile, or a full verified rollback profile, is available.
    private func completeBuiltInProfileHandoff(
        portHandoffDeadline: TimeInterval? = nil,
        isCurrent: @escaping () -> Bool,
        progressID: UUID,
        completion: @escaping (String?) -> Void
    ) {
        let selectedConfig = ConfigManager.selectConfigName
        let session = runtimeCoreSessionID
        let interactionGeneration = proxySelectionGeneration
        let remoteID = RemoteControlManager.selectConfig?.uuid
        let context = ApiRequest.runtimeConfigContext()
        let scope = runtimeConfigurationScope
        var validatedBaselineID: UUID?
        let scopeIsCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return isCurrent() && self.ownsRuntimeControl && !self.isTerminating && !self.isRestarting &&
                !ConfigManager.shared.isEnhancedModeActive && self.runtimeCoreSessionID == session &&
                self.proxySelectionGeneration == interactionGeneration &&
                RemoteControlManager.selectConfig?.uuid == remoteID && ApiRequest.runtimeConfigContext() == context
        }
        guard scopeIsCurrent() else {
            completion("Built-in profile handoff cancelled: lifecycle changed")
            return
        }
        updateRuntimeTransitionStatus(NSLocalizedString("Restoring and verifying local configuration…", comment: ""), id: progressID)
        Logger.log("[Built-in Handoff] stage=profile_apply session=\(session) baseline_kind=\(RuntimeConfigBaselineKind(confirmedProfile: confirmedRuntimeProfileName).rawValue)")
        requestConfigUpdateApplyingRuntimePatch(configName: selectedConfig,
                                               portHandoffDeadline: portHandoffDeadline, handoffIsCurrent: scopeIsCurrent,
                                               baselineState: { validatedBaselineID = $0 }, progressID: progressID) { [weak self] error in
            guard let self, scopeIsCurrent() else {
                completion("Built-in profile handoff cancelled: lifecycle changed")
                return
            }
            if error != nil, let validatedBaselineID {
                self.restoreVerifiedRuntimeBaselineIfAvailable(scope: scope, receiptID: validatedBaselineID)
            }
            let completeProfile = ConfigManager.shared.isRunning && self.isCoreConfigSnapshotVerified &&
                self.confirmedRuntimeProfileName != nil && !self.runtimeConfigTransactions.isUncertain
            guard completeProfile else {
                let reason = RuntimeConfigApplyDiagnostics.displayReason(error ?? "The selected profile was not verified")
                Logger.log("[Built-in Handoff] stage=profile_apply outcome=fenced session=\(session) baseline_kind=\(RuntimeConfigBaselineKind(confirmedProfile: self.confirmedRuntimeProfileName).rawValue) snapshot_verified=\(self.isCoreConfigSnapshotVerified) transaction_uncertain=\(self.runtimeConfigTransactions.isUncertain) reason=\(reason)", level: .error)
                if let error { Self.logPortConflictOwner(error) }
                self.fenceFailedBuiltInRecovery()
                completion("Built-in profile recovery failed; the incomplete core was stopped. \(reason)")
                return
            }
            if let error {
                Logger.log("[Built-in Handoff] stage=profile_apply outcome=profile_retained baseline_kind=profile reason=\(RuntimeConfigApplyDiagnostics.sanitize(error))", level: .warning)
                Self.logPortConflictOwner(error)
                clashResumeCallbacks()
                completion(error)
                return
            }
            Logger.log("[Built-in Handoff] stage=profile_apply outcome=verified baseline_kind=profile")
            clashResumeCallbacks()
            self.selectProxyGroupWithMemory()
            self.selectOutBoundModeWithMenory()
            MenuItemFactory.recreateProxyMenuItems(coreReloaded: true)
            NotificationCenter.default.post(name: .reloadDashboard, object: nil)
            guard scopeIsCurrent() else {
                completion("Built-in profile handoff cancelled: lifecycle changed")
                return
            }
            // The transaction already verified and published its readback.
            // Optional metadata refresh has a retry API that may never call
            // back on exhaustion; it must not hold the close token forever.
            self.syncConfig()
            completion(nil)
        }
    }

    private func verifyTunStatus(port: String, secret: String, generation: UInt64, launchID: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            guard generation == self.enhancedModeGeneration,
                  self.activeEnhancedModeLaunchID == launchID,
                  !self.isTerminating else { return }
            self.queryTunFromApi(port: port, secret: secret, generation: generation, launchID: launchID)
        }
    }

    private func tunInterfaceStates() -> [TunInterfaceState] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var statesByName: [String: TunInterfaceState] = [:]
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = ptr {
            defer { ptr = addr.pointee.ifa_next }
            let name = String(cString: addr.pointee.ifa_name)
            guard name.hasPrefix("utun") else { continue }

            let isUp = (addr.pointee.ifa_flags & UInt32(IFF_UP)) != 0
            guard let socketAddress = addr.pointee.ifa_addr else {
                statesByName[name] = TunInterfaceState(name: name, ipv4: nil, isUp: isUp)
                continue
            }

            var ipv4 = statesByName[name]?.ipv4
            if socketAddress.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(
                    socketAddress,
                    socklen_t(socketAddress.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                ipv4 = String(cString: hostname)
            }
            statesByName[name] = TunInterfaceState(name: name, ipv4: ipv4, isUp: isUp)
        }

        return statesByName.values.sorted { $0.name < $1.name }
    }

    private func enhancedModeTrafficIsFlowing() -> Bool {
        let age = Date().timeIntervalSince(latestTrafficUpdateTime)
        return age >= 0 &&
            age < Self.coreCPUActiveTrafficFreshness &&
            latestTrafficBytesPerSecond > 0
    }

    private func listenPort(from address: String?) -> Int {
        guard let address else { return 0 }
        guard let port = address.split(separator: ":").last else { return 0 }
        return Int(port) ?? 0
    }

    private func captureCoreReadinessHelper() -> ProxyConfigRemoteProcessProtocol? {
        dispatchPrecondition(condition: .onQueue(.main))
        return PrivilegedHelperManager.shared.helper()
    }

    private func currentCoreOwnsExpectedListeners(
        _ context: EnhancedModeLaunchContext,
        using helper: ProxyConfigRemoteProcessProtocol?
    ) -> EnhancedModeListenerOwnership {
        guard let helper else { return .unknown }
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var status: [String: Any]?
        let invocation: Void? = helper.getMihomoCoreStatus? { value in
            lock.lock()
            status = value as? [String: Any]
            lock.unlock()
            semaphore.signal()
        }
        guard invocation != nil,
              semaphore.wait(timeout: .now() + 0.35) == .success else { return .unknown }
        lock.lock()
        let value = status
        lock.unlock()
        guard let value,
              let binaryPath = Bundle.main.path(forResource: "mihomo_core", ofType: nil) else { return .unknown }
        guard let isRunning = (value["running"] as? NSNumber)?.boolValue else { return .unknown }
        guard isRunning else {
            return .notCurrentLaunch
        }
        guard let helperLaunchID = value["launchID"] as? String,
              !helperLaunchID.isEmpty,
              value["configPath"] as? String == context.configPath,
              EnhancedModeDNSReadinessPolicy.matchesExpectedCoreBinary(
                  value["binaryPath"] as? String,
                  bundlePath: binaryPath,
                  approvedPath: PrivilegedHelperManager.approvedCorePath
              ) else {
            return .notCurrentLaunch
        }

        let portStateType = EnhancedModeDNSReadinessPolicy.HelperListenerPortsState.self
        let tcpState = portStateType.init(rawValue: value["tcpListenPortsState"] as? String ?? "") ?? .unknown
        let udpState = portStateType.init(rawValue: value["udpListenPortsState"] as? String ?? "") ?? .unknown
        if tcpState == .notRunning || udpState == .notRunning {
            return .notCurrentLaunch
        }
        guard tcpState == .known, udpState == .known else {
            return .unknown
        }
        let tcpListenPorts = (value["tcpListenPorts"] as? [NSNumber])?.map(\.intValue) ?? []
        let udpListenPorts = (value["udpListenPorts"] as? [NSNumber])?.map(\.intValue) ?? []
        let apiPort = Int(context.apiPort) ?? 0
        let missingProxyPorts = context.proxyPorts.filter { !tcpListenPorts.contains($0) }
        enhancedModeReadinessLock.lock()
        let missingPortsChanged = enhancedModeLastMissingProxyPorts != missingProxyPorts
        enhancedModeLastMissingProxyPorts = missingProxyPorts
        enhancedModeReadinessLock.unlock()
        if missingPortsChanged, !missingProxyPorts.isEmpty {
            Logger.log(
                "Enhanced Mode launch \(context.launchID) does not own configured proxy port(s) " +
                    "\(missingProxyPorts); helperLaunchID=\(helperLaunchID), pid=\(value["pid"] ?? "unknown"), " +
                    "observed TCP=\(tcpListenPorts), UDP=\(udpListenPorts).",
                level: Date() < context.deadline ? .debug : .warning
            )
        }
        let ownsListeners = EnhancedModeDNSReadinessPolicy.currentLaunchOwnsDNSListeners(
            observed: .init(
                helperIsRunning: true,
                processID: (value["pid"] as? NSNumber)?.intValue ?? 0,
                helperConfigPath: value["configPath"] as? String,
                tcpListenPorts: tcpListenPorts,
                udpListenPorts: udpListenPorts,
                tcpListenPortsState: tcpState,
                udpListenPortsState: udpState
            ),
            expected: .init(
                expectedConfigPath: context.configPath,
                proxyPorts: context.proxyPorts,
                apiPort: apiPort,
                port: context.dnsPort
            )
        )
        guard ownsListeners else {
            return .missingProxyPorts(missingProxyPorts)
        }
        return .ready
    }

    private func enhancedDNSProbeHost(configPath: String) -> String {
        guard let text = try? String(contentsOfFile: configPath, encoding: .utf8),
              let root = (try? Yams.load(yaml: text)) as? [String: Any],
              let dns = root["dns"] as? [String: Any],
              let listen = dns["listen"] as? String,
              let host = EnhancedDNSProbeTargetPolicy.host(from: listen) else { return "127.0.0.1" }
        return host
    }

    private func expectedEnhancedDNSPortResponses(
        _ port: Int, host: String = "127.0.0.1"
    ) -> (udp: EnhancedModeDNSReadinessPolicy.Response, tcp: EnhancedModeDNSReadinessPolicy.Response)? {
        guard let responses = probeEnhancedDNS(port, host: host),
              let udp = responses.udp, let tcp = responses.tcp else { return nil }
        return (udp, tcp)
    }

    private func probeEnhancedDNS(
        _ port: Int, host: String
    ) -> (udp: EnhancedModeDNSReadinessPolicy.Response?, tcp: EnhancedModeDNSReadinessPolicy.Response?)? {
        guard port > 0 else { return nil }
        let transactionID = UInt16.random(in: UInt16.min ... UInt16.max)
        let question = EnhancedModeDNSReadinessPolicy.localQuestion(transactionID: transactionID)
        func query(type: Int32, payload: [UInt8]) -> EnhancedModeDNSReadinessPolicy.Response? {
            guard let response = BoundedDNSProbe.query(host: host, port: port, type: type, payload: payload) else { return nil }
            return EnhancedModeDNSReadinessPolicy.parseResponse(
                response, transactionID: transactionID, expectedQuestion: Array(question.dropFirst(12))
            )
        }

        let udp = query(type: SOCK_DGRAM, payload: question)
        let tcp = query(type: SOCK_STREAM, payload: question)
        if let udp, let tcp, udp.responseCode != tcp.responseCode || udp.answerCount != tcp.answerCount {
            Logger.log("Enhanced DNS UDP/TCP responses differ (rcode/answer count)", level: .warning)
        }
        return (udp?.hasResponseFlag == true ? udp : nil, tcp?.hasResponseFlag == true ? tcp : nil)
    }

    private func hasUsableEnhancedTunInterface(expectedDevice: String?) -> Bool {
        let activeInterfaces = tunInterfaceStates().filter { $0.isUp && $0.ipv4 != nil }
        let device = expectedDevice?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        if device.hasPrefix("utun") {
            return activeInterfaces.contains { $0.name.lowercased() == device }
        }

        if Settings.enhancedModeUseCustomConfig {
            return !activeInterfaces.isEmpty
        }

        return activeInterfaces.contains { $0.ipv4?.hasPrefix("198.18.") == true }
    }

    private func tunInterfaceSummaryForLog() -> String {
        let states = tunInterfaceStates()
        guard !states.isEmpty else { return "none" }
        return states.map { state in
            let address = state.ipv4 ?? "no IPv4"
            return "\(state.name)=\(address),\(state.isUp ? "up" : "down")"
        }.joined(separator: "; ")
    }

    private func checkTunInterface(expectedDevice: String?) {
        // Limit per-interface diagnostics to the device reported by this core.
        // Other VPNs may legitimately have utun interfaces without IPv4.
        let device = expectedDevice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let states = tunInterfaceStates().filter {
            !device.isEmpty && $0.name.caseInsensitiveCompare(device) == .orderedSame
        }
        for state in states {
            if let ipv4 = state.ipv4 {
                Logger.log(
                    "TUN interface \(state.name) has IPv4: \(ipv4), " +
                        "state=\(state.isUp ? "up" : "down")"
                )
            } else {
                Logger.log(
                    "TUN interface \(state.name) has NO IPv4, " +
                        "state=\(state.isUp ? "up" : "down")",
                    level: .warning
                )
            }
        }

        if !hasUsableEnhancedTunInterface(expectedDevice: nil) {
            let logPath = kConfigFolderPath + ".mihomo_core.log"
            let coreLog = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
            let tunError = coreLog.components(separatedBy: "\n")
                .first(where: { $0.contains("Start TUN") || $0.contains("operation not permitted") })
                ?? "Check Console.app for [mihomo_core] logs"
            Logger.log("TUN failed. Core log: \(tunError)", level: .error)
            NSUserNotificationCenter.default
                .post(title: NSLocalizedString("Enhanced Mode", comment: ""),
                      info: "TUN: \(tunError)")
        } else {
            Logger.log("TUN verified: \(tunInterfaceSummaryForLog())")
        }
    }

    private func queryTunFromApi(port: String, secret: String, generation: UInt64, launchID: UUID) {
        let url = URL(string: "http://127.0.0.1:\(port)/configs")!
        var request = URLRequest(url: url, timeoutInterval: 3)
        if !secret.isEmpty {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        URLSession.shared.dataTask(with: request) { data, _, _ in
            DispatchQueue.main.async {
                guard generation == self.enhancedModeGeneration,
                      self.activeEnhancedModeLaunchID == launchID,
                      !self.isTerminating else { return }
                guard let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tun = json["tun"] as? [String: Any] else {
                    self.checkTunInterface(expectedDevice: nil)
                    return
                }
                self.checkTunInterface(expectedDevice: tun["device"] as? String)
                let tunEnabled = tun["enable"] as? Bool ?? false
                let device = tun["device"] as? String ?? "unknown"
                let stack = tun["stack"] as? String ?? "unknown"
                Logger.log("API TUN status: enable=\(tunEnabled), device=\(device), stack=\(stack)")
            }
        }.resume()
    }

    private func verifySystemDNSTakeover(generation: UInt64, launchID: UUID, attemptsLeft: Int = 2,
                                         completion: @escaping (String?) -> Void) {
        guard generation == enhancedModeGeneration, activeEnhancedModeLaunchID == launchID,
              !isTerminating else { completion("DNS takeover verification superseded"); return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let response = self.expectedEnhancedDNSPortResponses(53, host: Self.tunDNSServer)
            DispatchQueue.main.async {
                guard generation == self.enhancedModeGeneration, self.activeEnhancedModeLaunchID == launchID,
                      !self.isTerminating else { completion("DNS takeover verification superseded"); return }
                if response != nil {
                    Logger.log("System DNS takeover verified through TUN over UDP and TCP")
                    completion(nil)
                } else if attemptsLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        self.verifySystemDNSTakeover(generation: generation, launchID: launchID,
                                                     attemptsLeft: attemptsLeft - 1, completion: completion)
                    }
                } else {
                    completion("System DNS was written, but TUN DNS takeover did not answer over UDP and TCP")
                }
            }
        }
    }

    private func rollbackEnhancedModeDNSFailure(
        error: String,
        generation: UInt64,
        launchID: UUID,
        completion: @escaping (String?) -> Void,
        resumeGate: EnhancedModeCoreResumeGate
    ) {
        restoreDNSAfterTun(expectedGeneration: generation) { [weak self] restoreError in
            guard let self, generation == self.enhancedModeGeneration,
                  self.activeEnhancedModeLaunchID == launchID, !self.isTerminating else { return }
            if let restoreError {
                self.blockActiveEnhancedModeOwnership(generation: generation, reason: restoreError)
                completion("\(error); DNS rollback failed: \(restoreError). The external core remains running")
                return
            }
            self.stopExternalCoreBounded(isCurrent: {
                generation == self.enhancedModeGeneration && self.activeEnhancedModeLaunchID == launchID && !self.isTerminating
            }) { stopError in
                if let stopError {
                    self.blockActiveEnhancedModeOwnership(generation: generation, reason: stopError)
                    completion("\(error); external core stop could not be confirmed: \(stopError)")
                    return
                }
                ConfigManager.shared.isEnhancedModeActive = false
                self.activeEnhancedModeClientLaunchID = nil
                self.activeEnhancedModeConfigPath = nil
                self.refreshStatusItemViewStatus()
                // Process exit does not prove the kernel released the old
                // core's TCP endpoints. Wait for the bind to succeed first.
                let rollbackCurrent: () -> Bool = {
                    generation == self.enhancedModeGeneration && !self.isTerminating
                }
                self.waitForBuiltInProxyPort(isCurrent: rollbackCurrent) { handoffError in
                    guard rollbackCurrent() else { return }
                    if let handoffError {
                        self.isBuiltInCoreResumeRetryAvailable = true
                        ConfigManager.shared.isRunning = false
                        self.refreshStatusItemViewStatus()
                        completion(self.combiningFailure(error, resumeError: handoffError))
                        return
                    }
                    completion(self.combiningFailure(
                        error,
                        resumeError: self.resumeEnhancedModeCallbacksIfNeeded(
                            alreadySuspended: true,
                            resumeGate: resumeGate
                        )
                    ))
                }
            }
        }
    }

    /// The core opens bootstrap listeners before synchronously applying its
    /// frozen checkpoint. Both configurations need to be bindable first.
    private func waitForBuiltInProxyPort(
        deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + RuntimePortHandoffWaiter.defaultTimeout,
        useStartupOverrides: Bool = false,
        isCurrent: @escaping () -> Bool,
        progressID: UUID? = nil,
        completion: @escaping (String?) -> Void
    ) {
        let checkpoint = builtInRecoveryCheckpoint
        let portOverride = useStartupOverrides ? Settings.proxyPort : 0
        let allowLANOverride = useStartupOverrides && Settings.builtInApiMode ? ConfigManager.allowConnectFromLan : nil
        let session = runtimeCoreSessionID
        let current: () -> Bool = { [weak self] in
            guard let self, isCurrent(), self.ownsRuntimeControl, !self.isRestarting,
                  self.runtimeCoreSessionID == session, self.builtInRecoveryCheckpoint == checkpoint else { return false }
            return !useStartupOverrides || (Settings.proxyPort == portOverride &&
                (Settings.builtInApiMode ? ConfigManager.allowConnectFromLan : nil) == allowLANOverride)
        }
        DispatchQueue.global(qos: .utility).async {
            var endpoints = Set<RuntimePortHandoffWaiter.Endpoint>()
            if let text = try? String(contentsOfFile: kDefaultConfigFilePath, encoding: .utf8),
               let root = (try? Yams.load(yaml: text)) as? [String: Any] {
                endpoints.formUnion(RuntimePortHandoffWaiter.bootstrapEndpoints(in: root, proxyPortOverride: portOverride,
                                                                              allowLANOverride: allowLANOverride))
            }
            if let checkpoint, let text = String(data: checkpoint, encoding: .utf8),
               let root = (try? Yams.load(yaml: text)) as? [String: Any] {
                endpoints.formUnion(RuntimePortHandoffWaiter.endpoints(in: root))
            }
            let requested = RuntimePortHandoffWaiter.sortedEndpoints(endpoints)
            DispatchQueue.main.async {
                self.waitForRuntimeProxyPorts(requested, stage: "bootstrap_checkpoint", deadline: deadline,
                                              isCurrent: current, progressID: progressID, completion: completion)
            }
        }
    }

    private func waitForBuiltInProfilePorts(
        in candidate: [String: Any],
        baseline: [String: Any]?,
        deadline: TimeInterval,
        isCurrent: @escaping () -> Bool,
        progressID: UUID? = nil,
        completion: @escaping (String?) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            let endpoints = RuntimePortHandoffWaiter.endpoints(in: candidate, excluding: baseline)
            DispatchQueue.main.async {
                self.waitForRuntimeProxyPorts(endpoints, stage: "selected_profile", deadline: deadline,
                                              isCurrent: isCurrent, progressID: progressID, completion: completion)
            }
        }
    }

    private func waitForRuntimeProxyPorts(
        _ endpoints: [RuntimePortHandoffWaiter.Endpoint],
        stage: String,
        deadline: TimeInterval,
        isCurrent: @escaping () -> Bool,
        progressID: UUID? = nil,
        completion: @escaping (String?) -> Void
    ) {
        let labels = Set(endpoints.map { "\($0.port)/\($0.transport.rawValue)" }).sorted().joined(separator: ",")
        let started = ProcessInfo.processInfo.systemUptime
        let previousStatus = runtimeTransitionMenuItem?.title
        RuntimePortHandoffWaiter.wait(for: endpoints, deadline: deadline, isCurrent: isCurrent,
            onWaiting: { ports in
                Logger.log("[Port Handoff] stage=\(stage) outcome=waiting ports=\(ports) requested=\(labels)", level: .warning)
                if let progressID {
                    let portList = ports.map(String.init).joined(separator: ", ")
                    let message = String(format: NSLocalizedString("Waiting for proxy ports %@ to become available…", comment: ""), portList)
                    self.updateRuntimeTransitionStatus(message, id: progressID)
                }
            }) { error in
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
                if let error {
                    Logger.log("[Port Handoff] stage=\(stage) outcome=failed elapsed_ms=\(elapsed) reason=\(RuntimeConfigApplyDiagnostics.sanitize(error))", level: .error)
                } else {
                    Logger.log("[Port Handoff] stage=\(stage) outcome=bind_ready elapsed_ms=\(elapsed) requested=\(labels)")
                    if let progressID, let previousStatus {
                        self.updateRuntimeTransitionStatus(previousStatus, id: progressID)
                    }
                }
                completion(error)
            }
    }

    private func dnsHelperClient() -> TunDNSHelperClient? {
        guard let helper = PrivilegedHelperManager.shared.helper() else { return nil }
        return TunDNSHelperClient(
            capture: { filterInterface, reply in
                let invocation: Void? = helper.captureDNS?(filterInterface: filterInterface) { info in
                    reply(info as? [String: Any] ?? ["error": "DNS capture returned no snapshot"])
                }
                if invocation == nil { reply(["error": "Installed helper does not support transactional DNS capture"]) }
            },
            apply: { snapshot, servers, reply in
                let invocation: Void? = helper.applyDNS?(snapshot: snapshot, servers: servers, reply: reply)
                if invocation == nil { reply("Installed helper does not support transactional DNS apply") }
            },
            restore: { snapshot, reply in
                let invocation: Void? = helper.getHelperProtocolVersion? { version in
                    // Protocol 5 has the same DNS restore ABI. Keep journal
                    // recovery available while an authorized update replaces it.
                    let restoreCompatibleVersions: Set<UInt> = [5, UInt(CLASHFX_HELPER_PROTOCOL_VERSION)]
                    guard restoreCompatibleVersions.contains(version) else {
                        reply("DNS restore requires the current helper protocol; recovery journal retained")
                        return
                    }
                    helper.restoreDNS(withSavedInfo: snapshot, filterInterface: Settings.filterInterface, reply: reply)
                }
                if invocation == nil { reply("Cannot verify the DNS helper protocol; recovery journal retained") }
            },
            flush: { reply in helper.flushDNSCache(reply: reply) }
        )
    }

    private func overrideDNSForTun(generation: UInt64? = nil, launchID: UUID? = nil,
                                   completion: ((String?) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        let isCurrent = { [weak self] in
            guard let self, !self.isTerminating else { return false }
            guard let generation, let launchID else { return true }
            return generation == self.enhancedModeGeneration && self.activeEnhancedModeLaunchID == launchID
        }
        guard isCurrent() else { completion?("DNS apply superseded"); return }
        guard let client = dnsHelperClient() else { completion?("DNS helper unavailable"); return }
        tunDNSController.apply(client: client, servers: [Self.tunDNSServer],
                               filterInterface: Settings.filterInterface,
                               timeout: Self.tunDNSRestoreTimeout, isCurrent: isCurrent) { error in
            if let error {
                Logger.log("TUN DNS apply failed: \(error)", level: .error)
            } else {
                Logger.log("TUN DNS write verified: system DNS → \(Self.tunDNSServer)")
            }
            completion?(error)
        }
    }

    /// Do not replace a helper while a launch or DNS handoff is in progress.
    /// The manager stops the old core only after this restore is verified.
    func restoreDNSBeforePrivilegedHelperUpdate(completion: @escaping (String?) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard ownsRuntimeControl, !isTerminating, !isEnhancedModeTransitionInProgress else {
            completion("Helper update deferred until the current runtime transition completes")
            return
        }
        let generation = enhancedModeGeneration
        restoreDNSAfterTun(expectedGeneration: generation) { [weak self] error in
            guard let self, generation == self.enhancedModeGeneration, !self.isTerminating else {
                completion("Helper update cancelled because the runtime changed")
                return
            }
            completion(error)
        }
    }

    private func restoreDNSAfterTun(
        reapplyTunIfLate: Bool = false,
        expectedGeneration: UInt64? = nil,
        completion: ((String?) -> Void)? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard hasSavedDNSInfo else { completion?(nil); return }
        guard let client = dnsHelperClient() else {
            let error = "DNS helper unavailable; recovery journal retained"
            Logger.log(error, level: .error)
            completion?(error)
            return
        }
        // Entire operations are serialized: a late restore cannot overtake a
        // newer queued apply, including wake recovery after an XPC timeout.
        tunDNSController.restore(client: client, timeout: Self.tunDNSRestoreTimeout,
                                 isCurrent: { [weak self] in
                                     guard let self else { return false }
                                     return expectedGeneration == nil || expectedGeneration == self.enhancedModeGeneration
                                 }) { error in
            if let error {
                Logger.log("TUN DNS restore failed: \(error)", level: .error)
            } else {
                Logger.log("TUN DNS settings restored and verified")
            }
            completion?(error)
        }
    }

    func cleanupEnhancedModeForTermination(completion: @escaping (String?) -> Void) {
        let generation: UInt64
        enhancedModeLifecycle.invalidate()
        generation = enhancedModeGeneration
        expectedEnhancedDNSPort = 0
        guard isEnhancedModeCleanupRequired else {
            completion(nil)
            return
        }

        let ownershipBlock: EnhancedModeOwnershipBlock
        if let existingBlock = enhancedModeOwnershipBlock {
            ownershipBlock = existingBlock
        } else if let launchID = activeEnhancedModeClientLaunchID,
                  let configPath = activeEnhancedModeConfigPath {
            ownershipBlock = installEnhancedModeOwnershipBlock(
                requestID: UUID(),
                generation: generation,
                launchID: launchID,
                configPath: configPath
            )
        } else {
            completion("External core is active but its launch identity is unavailable")
            return
        }

        restoreDNSAfterTun { [weak self] dnsError in
            guard let self else {
                completion("ClashFX cleanup was cancelled")
                return
            }
            if let dnsError { completion(dnsError); return }
            self.reconcileUncertainEnhancedCoreOwnership(
                ownershipBlock,
                allowTerminating: true
            ) { error in
                guard let error else {
                    ConfigManager.shared.isEnhancedModeActive = false
                    ConfigManager.shared.isRunning = false
                    self.activeEnhancedModeClientLaunchID = nil
                    self.activeEnhancedModeConfigPath = nil
                    Logger.log("Enhanced Mode cleanup finished")
                    completion(nil)
                    return
                }
                Logger.log("Enhanced Mode cleanup could not confirm core exit: \(error)", level: .error)
                self.blockActiveEnhancedModeOwnership(
                    generation: self.enhancedModeGeneration,
                    reason: error
                )
                completion(error)
            }
        }
    }

    private func cleanupStaleMihomoCoreOnLaunch(
        attemptsLeft: Int? = nil,
        completion: @escaping (StartupCoreCleanupEvidence) -> Void
    ) {
        let attemptsRemaining = attemptsLeft ?? AppDelegate.staleEnhancedCoreCleanupMaxAttempts
        guard !didCompleteStaleEnhancedCoreCleanup else {
            completion(.confirmedAbsent)
            return
        }

        let finishAttempt: (StartupCoreCleanupEvidence) -> Void = { [weak self] evidence in
            guard let self = self else {
                completion(.unknown)
                return
            }
            guard !StartupCoreHandoffPolicy.mayStartBuiltInCore(after: evidence) else {
                self.didCompleteStaleEnhancedCoreCleanup = true
                Logger.log("Stale mihomo_core cleanup confirmed before built-in handoff")
                completion(evidence)
                return
            }
            self.didCompleteStaleEnhancedCoreCleanup = false
            guard attemptsRemaining > 1 else {
                Logger.log(
                    "Stale mihomo_core cleanup remained unconfirmed after bounded attempts: \(evidence)",
                    level: .error
                )
                completion(evidence)
                return
            }
            Logger.log(
                "Stale mihomo_core cleanup is unconfirmed (\(evidence)); retrying with \(attemptsRemaining - 1) attempts left",
                level: .warning
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.staleEnhancedCoreCleanupRetryDelay) { [weak self] in
                self?.cleanupStaleMihomoCoreOnLaunch(
                    attemptsLeft: attemptsRemaining - 1,
                    completion: completion
                )
            }
        }

        guard PrivilegedHelperManager.shared.isHelperCheckFinished.value else {
            let waitDisposable = CompositeDisposable()
            let settlement = ManagedOperationSettlement<Bool> { [weak self] helperReady in
                waitDisposable.dispose()
                DispatchQueue.main.async {
                    guard let self = self else {
                        completion(.unknown)
                        return
                    }
                    if helperReady {
                        self.cleanupStaleMihomoCoreOnLaunch(
                            attemptsLeft: attemptsLeft,
                            completion: completion
                        )
                    } else {
                        finishAttempt(.unknown)
                    }
                }
            }
            waitDisposable.insert(
                PrivilegedHelperManager.shared.isHelperCheckFinished
                    .filter { $0 }
                    .take(1)
                    .subscribe(onNext: { _ in _ = settlement.finish(true) })
            )
            settlement.scheduleTimeout(
                after: Self.staleEnhancedCoreCleanupTimeout,
                outcome: { false }
            )
            PrivilegedHelperManager.shared.refreshReadiness(
                timeout: Self.staleEnhancedCoreCleanupTimeout
            ) { ready in
                _ = settlement.finish(ready)
            }
            return
        }

        if hasSavedDNSInfo {
            restoreDNSAfterTun { [weak self] error in
                if let error { finishAttempt(.failed(error)); return }
                self?.cleanupStaleMihomoCoreOnLaunch(attemptsLeft: attemptsLeft, completion: completion)
            }
            return
        }

        guard let binaryPath = Bundle.main.path(forResource: "mihomo_core", ofType: nil) else {
            finishAttempt(.failed("mihomo_core not found"))
            return
        }
        var cleanupSettlement: ManagedOperationSettlement<StartupCoreCleanupEvidence>?
        guard let helper = PrivilegedHelperManager.shared.helper(failture: {
            _ = cleanupSettlement?.finish(.unknown)
        }) else {
            finishAttempt(.unknown)
            return
        }

        Logger.log("Cleanup stale mihomo_core from previous session", level: .info)
        let activeCleanupSettlement = ManagedOperationSettlement<StartupCoreCleanupEvidence> { [weak self] evidence in
            DispatchQueue.main.async {
                guard let self = self else {
                    completion(.unknown)
                    return
                }
                guard case .confirmedStopped = evidence else {
                    finishAttempt(evidence)
                    return
                }
                self.verifyStaleCoreIsStopped { statusEvidence in
                    finishAttempt(statusEvidence)
                }
            }
        }
        cleanupSettlement = activeCleanupSettlement
        activeCleanupSettlement.scheduleTimeout(
            after: Self.staleEnhancedCoreCleanupTimeout,
            outcome: { .unknown }
        )
        helper.cleanupMihomoCore(
            withBinaryPath: binaryPath,
            configPath: kConfigFolderPath + ".enhanced_config.",
            homeDir: kConfigFolderPath
        ) { error in
            if let error {
                Logger.log("Stale mihomo_core cleanup failed: \(error)", level: .warning)
                _ = activeCleanupSettlement.finish(.failed(error))
            } else {
                _ = activeCleanupSettlement.finish(.confirmedStopped)
            }
        }
    }

    private func verifyStaleCoreIsStopped(completion: @escaping (StartupCoreCleanupEvidence) -> Void) {
        let settlement = ManagedOperationSettlement<StartupCoreCleanupEvidence>(completion: completion)
        settlement.scheduleTimeout(
            after: Self.staleEnhancedCoreCleanupTimeout,
            outcome: { .unknown }
        )
        guard let helper = PrivilegedHelperManager.shared.helper(failture: {
            _ = settlement.finish(.unknown)
        }) else {
            _ = settlement.finish(.unknown)
            return
        }
        let invocation: Void? = helper.getMihomoCoreStatus? { status in
            guard let status,
                  let running = (status["running"] as? NSNumber)?.boolValue else {
                _ = settlement.finish(.unknown)
                return
            }
            if running {
                _ = settlement.finish(.failed("helper still reports a running core"))
            } else {
                _ = settlement.finish(.confirmedAbsent)
            }
        }
        if invocation == nil {
            _ = settlement.finish(.unknown)
        }
    }

    private func continueStartupAfterCoreCleanup(_ evidence: StartupCoreCleanupEvidence) {
        guard !isTerminating, !ConfigManager.shared.isEnhancedModeActive else { return }
        guard StartupCoreHandoffPolicy.mayStartBuiltInCore(after: evidence) else {
            startupCoreHandoffRetryAvailable = true
            Logger.log(
                "Startup core cleanup could not verify stale-core exit (\(evidence)); keeping built-in core stopped",
                level: .error
            )
            watchForStartupHelperRecovery()
            let scheduled = startupCoreRecovery.schedule { [weak self] in self?.retryStartupCoreHandoff() }
            if !scheduled {
                Logger.log("Startup recovery budget exhausted; waiting for a network/helper event or explicit retry", level: .error)
            }
            return
        }

        startupCoreRecovery.cancel()
        startupCoreHandoffRetryAvailable = false
        startupHelperRecoveryDisposable?.dispose()
        startupHelperRecoveryDisposable = nil
        loadInitialConfigurationAfterCoreCleanup()
    }

    /// Returning from a remote controller may be the first local activation.
    /// `true` means loading (or waiting for safe startup), so the caller must
    /// not publish a zero-port bootstrap readback as an active local profile.
    func loadLocalConfigurationIfNeededAfterControlScopeChange() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard ownsRuntimeControl, !isTerminating, !isRestarting, RemoteControlManager.selectConfig == nil else { return false }
        guard enhancedModeOwnershipBlock == nil else {
            Logger.log("[Startup Configuration] stage=local_activation outcome=blocked reason=external_ownership_unconfirmed", level: .warning)
            return true
        }
        let hasRunningCore = ConfigManager.shared.isEnhancedModeActive || ConfigManager.shared.isRunning
        guard !hasRunningCore || confirmedRuntimeProfileName != ConfigManager.selectConfigName else { return false }
        if hasRunningCore, ConfigManager.shared.isEnhancedModeActive || confirmedRuntimeProfileName != nil {
            // A selection can change while controlling a remote core. Apply it
            // through the normal transaction without repeating Enhanced startup.
            Logger.log("[Startup Configuration] stage=local_activation outcome=profile_reload")
            updateConfig(configName: ConfigManager.selectConfigName, showNotification: false)
            return true
        }
        guard didCompleteStaleEnhancedCoreCleanup else {
            Logger.log("[Startup Configuration] stage=local_activation outcome=waiting reason=stale_core_cleanup")
            if startupCoreHandoffRetryAvailable { retryStartupCoreHandoff(resetRecoveryBudget: true) }
            return true
        }
        Logger.log("[Startup Configuration] stage=local_activation outcome=loading")
        loadInitialConfigurationAfterCoreCleanup()
        return true
    }

    private func loadInitialConfigurationAfterCoreCleanup() {
        guard ownsRuntimeControl, !isTerminating, !isRestarting else {
            Logger.log("[Startup Configuration] stage=skipped reason=local_runtime_unavailable")
            return
        }
        guard RemoteControlManager.selectConfig == nil else {
            finishLocalStartupForRemoteControl()
            return
        }
        let profile = ConfigManager.selectConfigName
        startupConfigurationFailure = nil
        Logger.log("[Startup Configuration] stage=profile_load begin")
        updateConfig(showNotification: false, showError: false) { [weak self] error in
            guard let self = self, self.ownsRuntimeControl, !self.isTerminating, !self.isRestarting else { return }
            guard RemoteControlManager.selectConfig == nil else {
                self.finishLocalStartupForRemoteControl()
                return
            }
            let wantsEnhanced = ClaudeProxyLockPolicy.requiresEnhancedMode(
                lockEnabled: Settings.claudeProxyLockEnabled, preferredEnhancedMode: Settings.enhancedMode
            )
            if let error {
                let safe = RuntimeConfigApplyDiagnostics.sanitize(error)
                Logger.log("[Startup Configuration] stage=profile_load outcome=failed enhanced_pending=\(wantsEnhanced) reason=\(safe)", level: .error)
                if wantsEnhanced, ConfigManager.selectConfigName == profile {
                    self.startupConfigurationFailure = (profile, safe)
                }
            } else {
                Logger.log("[Startup Configuration] stage=profile_load outcome=verified")
            }
            self.completeInitialConfigLoadForProxyRecovery(error: error)
            self.updateLoggingLevel()
            // A modal startup alert must not block restoration of the requested mode.
            self.restoreEnhancedModeIfNeeded()
            if let error, !wantsEnhanced, ConfigManager.selectConfigName == profile {
                if self.confirmedRuntimeProfileName == nil, self.enhancedModeOwnershipBlock == nil,
                   !ConfigManager.shared.isEnhancedModeActive {
                    self.fenceFailedBuiltInRecovery()
                    Logger.log("[Startup Configuration] stage=failed outcome=blocked baseline_kind=startup listeners=suspended", level: .error)
                }
                UpdateConfigAction.showError(text: error, configName: profile)
            }
        }
    }

    private func finishLocalStartupForRemoteControl() {
        guard RemoteControlManager.selectConfig != nil else { return }
        startupConfigurationFailure = nil
        finishStartupProxyRecovery(generation: startupProxyRecoveryGeneration, success: false,
                                   reason: "local startup cancelled by remote control selection")
        startupSystemProxyHealthVerified = false
        if ConfigManager.shared.proxyPortAutoSet, !ConfigManager.shared.proxyShouldPaused.value {
            // Preserve intent until a subsequently confirmed local profile requests
            // recovery, including a return that keeps the same listener ports.
            wakeSystemProxyRecoveryRequested = true
        }
        requestSystemProxyAutoRecovery()
        Logger.log("[Startup Configuration] stage=skipped reason=remote_control_selected recovery_wait=ended")
    }

    private func retryStartupCoreHandoff(resetRecoveryBudget: Bool = false) {
        guard claudeLockChange == nil, !isEnhancedModeTransitionInProgress,
              !ConfigManager.shared.isEnhancedModeActive else { return }
        guard !didCompleteStaleEnhancedCoreCleanup,
              startupCoreHandoffRetryAvailable,
              !isStartupCoreHandoffRetryInProgress,
              !isTerminating,
              !isRestarting else { return }
        if resetRecoveryBudget { startupCoreRecovery.begin() }
        startupCoreRecovery.cancelPending()
        isStartupCoreHandoffRetryInProgress = true
        enhancedModeMenuItem.isEnabled = false
        PrivilegedHelperManager.shared.refreshReadiness(timeout: Self.staleEnhancedCoreCleanupTimeout) { [weak self] ready in
            guard let self, !self.isTerminating, !self.isRestarting else { return }
            guard ready else {
                self.isStartupCoreHandoffRetryInProgress = false
                self.enhancedModeMenuItem.isEnabled = true
                self.continueStartupAfterCoreCleanup(.failed("Helper did not answer the startup recovery probe"))
                return
            }
            self.cleanupStaleMihomoCoreOnLaunch { [weak self] evidence in
                guard let self else { return }
                self.isStartupCoreHandoffRetryInProgress = false
                self.enhancedModeMenuItem.isEnabled = true
                self.continueStartupAfterCoreCleanup(evidence)
            }
        }
    }

    private func watchForStartupHelperRecovery() {
        guard !didCompleteStaleEnhancedCoreCleanup,
              !isTerminating,
              startupHelperRecoveryDisposable == nil else { return }

        let readiness = PrivilegedHelperManager.shared.isHelperCheckFinished
        let readinessEvents = readiness.asObservable()
        let futureReadiness = readiness.value ? readinessEvents.skip(1) : readinessEvents
        startupHelperRecoveryDisposable = futureReadiness
            .filter { $0 }
            .take(1)
            .observe(on: MainScheduler.instance)
            .subscribe(onNext: { [weak self] _ in
                guard let self else { return }
                self.startupHelperRecoveryDisposable?.dispose()
                self.startupHelperRecoveryDisposable = nil
                self.retryStartupCoreHandoff()
            })
    }

    private func restoreEnhancedModeIfNeeded() {
        guard claudeLockChange == nil else { return }
        if ClaudeProxyLockPolicy.requiresEnhancedMode(
            lockEnabled: Settings.claudeProxyLockEnabled, preferredEnhancedMode: Settings.enhancedMode
        ), !Settings.enhancedMode {
            Settings.enhancedMode = true
            Logger.log("Restoring required Enhanced Mode for persisted Claude Proxy Lock")
        }
        guard Settings.enhancedMode else {
            enhancedModeLifecycle.cancelRestore()
            return
        }
        let restoreGeneration = enhancedModeLifecycle.beginRestore()
        let prepareAndRestore = { [weak self] in
            guard let self,
                  self.enhancedModeLifecycle.isCurrentRestore(
                      restoreGeneration,
                      isTerminating: self.isTerminating
                  ) else { return }
            guard Settings.enhancedMode else {
                self.enhancedModeLifecycle.finishRestore(generation: restoreGeneration)
                return
            }
            self.restoreEnhancedMode(
                attemptsLeft: Self.enhancedModeRestoreMaxAttempts,
                restoreGeneration: restoreGeneration
            )
        }

        if PrivilegedHelperManager.shared.isHelperCheckFinished.value {
            prepareAndRestore()
            return
        }

        Logger.log("Waiting for helper before Enhanced Mode restore")
        PrivilegedHelperManager.shared.isHelperCheckFinished
            .filter { $0 }
            .take(1)
            .observe(on: MainScheduler.instance)
            .subscribe(onNext: { _ in
                prepareAndRestore()
            })
            .disposed(by: disposeBag)
    }

    private func restoreEnhancedMode(attemptsLeft: Int, restoreGeneration: UInt64) {
        guard claudeLockChange == nil else { return }
        guard enhancedModeLifecycle.isCurrentRestore(
            restoreGeneration,
            isTerminating: isTerminating
        ) else { return }
        guard Settings.enhancedMode else {
            enhancedModeLifecycle.finishRestore(generation: restoreGeneration)
            return
        }

        let retryOrFail: (String) -> Void = { [weak self] error in
            guard let self = self,
                  self.enhancedModeLifecycle.isCurrentRestore(
                      restoreGeneration,
                      isTerminating: self.isTerminating
                  ) else { return }

            if attemptsLeft > 1, Settings.enhancedMode {
                Logger.log("Failed to restore Enhanced Mode: \(error). Retrying in \(Self.enhancedModeRestoreRetryDelay)s (\(attemptsLeft - 1) left)", level: .warning)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.enhancedModeRestoreRetryDelay) { [weak self] in
                    guard let self,
                          self.enhancedModeLifecycle.isCurrentRestore(
                              restoreGeneration,
                              isTerminating: self.isTerminating
                          ) else { return }
                    self.restoreEnhancedMode(
                        attemptsLeft: attemptsLeft - 1,
                        restoreGeneration: restoreGeneration
                    )
                }
                return
            }

            self.enhancedModeLifecycle.finishRestore(generation: restoreGeneration)
            self.finishFailedEnhancedModeRestore(error: error)
        }

        guard ConfigManager.shared.isRunning else {
            // A stopped built-in core must be resumed here; repeating the same
            // failed check can never succeed once the old listener is gone.
            guard isBuiltInCoreResumeRetryAvailable, enhancedModeOwnershipBlock == nil,
                  !isRestarting, !isTerminating else {
                retryOrFail(NSLocalizedString("Failed to restart built-in core", comment: ""))
                return
            }
            let current: () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.enhancedModeLifecycle.isCurrentRestore(
                    restoreGeneration, isTerminating: self.isTerminating) && !self.isRestarting
            }
            clashSuspendCore()
            waitForBuiltInProxyPort(isCurrent: current) { [weak self] handoffError in
                guard let self, current() else { return }
                if let handoffError {
                    retryOrFail(handoffError)
                    return
                }
                if let resumeError = self.checkedResumeBuiltInCore() {
                    retryOrFail(resumeError)
                    return
                }
                clashResumeCallbacks()
                Logger.log("[Built-in Handoff] stage=restore_retry outcome=resumed")
                self.restoreEnhancedMode(attemptsLeft: attemptsLeft, restoreGeneration: restoreGeneration)
            }
            return
        }

        guard PrivilegedHelperManager.shared.isHelperCheckFinished.value else {
            retryOrFail(NSLocalizedString("Helper not available", comment: ""))
            return
        }

        guard didCompleteStaleEnhancedCoreCleanup else {
            retryOrFail(NSLocalizedString("Helper not available", comment: ""))
            return
        }

        enhancedModeMenuItem.isEnabled = false
        enableEnhancedMode(preservingRestoreGeneration: restoreGeneration) { [weak self] generation, error in
            guard let self = self,
                  self.enhancedModeLifecycle.isCurrentRestore(
                      restoreGeneration,
                      isTerminating: self.isTerminating
                  ) else { return }
            guard EnhancedModeLifecyclePolicy.shouldApplyLifecycleCompletion(
                generation: generation,
                currentGeneration: self.enhancedModeGeneration,
                isTerminating: self.isTerminating
            ) else {
                self.enhancedModeLifecycle.finishRestore(generation: restoreGeneration)
                return
            }
            self.enhancedModeMenuItem.isEnabled = true
            if let error = error {
                retryOrFail(error)
            } else {
                self.enhancedModeLifecycle.finishRestore(generation: restoreGeneration)
                self.enhancedModeMenuItem.state = .on
                if self.startupConfigurationFailure != nil {
                    Logger.log("[Startup Configuration] stage=enhanced_restore outcome=verified initial_failure=recovered")
                    self.startupConfigurationFailure = nil
                }
                Logger.log("Enhanced Mode restored successfully")
                self.scheduleEnhancedModePostToggleRefresh()
            }
        }
    }

    private func finishFailedEnhancedModeRestore(error: String) {
        if automaticRecoverySelections != nil {
            automaticRecoveryNeedsRetry = true
            Settings.enhancedMode = true
            if enhancedModeOwnershipBlock == nil { ConfigManager.shared.isRunning = false }
            enhancedModeMenuItem.isEnabled = true
            enhancedModeMenuItem.state = .mixed
            enhancedModeRuntimeHealthSummary = "recovery failed; proxy selection checkpoint retained"
            Logger.log("[Automatic Recovery] id=\(automaticRecoveryID?.uuidString ?? "unknown") stage=failed outcome=blocked code=runtime-restore-failed checkpoint retained; no bypass/built-in fallback: \(error)", level: .error)
            NSUserNotificationCenter.default.post(title: "ClashFX recovery failed",
                                                  info: "The selected proxy could not be restored. Automatic fallback was blocked. Use Enhanced Mode to retry; check diagnostic logs for details.")
            refreshStatusItemViewStatus()
            return
        }
        if let startupFailure = startupConfigurationFailure,
           startupFailure.profile == ConfigManager.selectConfigName, confirmedRuntimeProfileName == nil {
            startupConfigurationFailure = nil
            Settings.enhancedMode = true
            enhancedModeMenuItem.isEnabled = true
            enhancedModeMenuItem.state = .mixed
            enhancedModeRuntimeHealthSummary = "startup profile unconfirmed; waiting for retry"
            let reason = RuntimeConfigApplyDiagnostics.sanitize(
                "Startup profile failed: \(startupFailure.reason); Enhanced Mode failed: \(error)"
            )
            Logger.log("[Startup Configuration] stage=failed outcome=blocked baseline_kind=startup no_automatic_bypass reason=\(reason)", level: .error)
            NSUserNotificationCenter.default.postConfigErrorNotice(msg: reason)
            if enhancedModeOwnershipBlock == nil {
                fenceFailedBuiltInRecovery()
                restoreDNSAfterTun { [weak self] _ in self?.scheduleEnhancedModePostToggleRefresh() }
            }
            return
        }
        if enhancedModeOwnershipBlock != nil {
            // DNS rollback or core exit could not be confirmed. Do not report
            // an inactive tunnel or forget its recovery identity.
            enhancedModeMenuItem.isEnabled = true
            enhancedModeMenuItem.state = ConfigManager.shared.isEnhancedModeActive ? .on : .mixed
            Logger.log("Enhanced Mode recovery remains isolated with its DNS journal retained: \(error)", level: .error)
            scheduleEnhancedModePostToggleRefresh()
            return
        }
        Settings.enhancedMode = Settings.claudeProxyLockEnabled
        ConfigManager.shared.isEnhancedModeActive = false
        enhancedModeMenuItem.isEnabled = true
        enhancedModeMenuItem.state = Settings.claudeProxyLockEnabled ? .mixed : .off
        Logger.log("Failed to restore Enhanced Mode: \(error)", level: .error)
        restoreDNSAfterTun { [weak self] _ in
            self?.scheduleEnhancedModePostToggleRefresh()
        }
    }

    @IBAction func actionAllowFromLan(_ sender: NSMenuItem) {
        guard claudeLockChange == nil else { return }
        let requested = !ConfigManager.allowConnectFromLan
        let scope = runtimeConfigurationScope
        ApiRequest.updateAllowLan(allow: requested) { [weak self] succeeded in
            guard let self, self.runtimeConfigurationScope == scope else { return }
            if succeeded {
                ConfigManager.allowConnectFromLan = requested
            } else {
                self.isCoreConfigSnapshotVerified = false
                Logger.log("Core rejected the requested LAN listener change", level: .warning)
            }
            self.syncConfig()
        }
    }

    @IBAction func actionStartAtLogin(_ sender: NSMenuItem) {
        LaunchAtLogin.shared.isEnabled = !LaunchAtLogin.shared.isEnabled
    }

    @IBAction func actionSwitchProxyMode(_ sender: NSMenuItem) {
        let mode: ClashProxyMode
        switch sender {
        case proxyModeGlobalMenuItem:
            mode = .global
        case proxyModeDirectMenuItem:
            mode = .direct
        case proxyModeRuleMenuItem:
            mode = .rule
        default:
            return
        }
        switchProxyMode(mode: mode, source: .menu)
    }

    func switchProxyMode(
        mode: ClashProxyMode,
        source: OutboundModeChangeSource = .menu
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.switchProxyMode(mode: mode, source: source)
            }
            return
        }

        guard claudeLockChange == nil, !isEnhancedModeTransitionInProgress,
              !isRestoringProxySelection else { return }
        guard !Settings.claudeProxyLockEnabled || mode == .rule else {
            presentClaudeProxyLockProtectionNotice()
            return
        }

        desiredOutboundMode = mode
        enqueueOutboundModeChange(
            mode: mode,
            source: source,
            closeConnections: false
        )
    }

    private func enqueueOutboundModeChange(
        mode: ClashProxyMode,
        source: OutboundModeChangeSource,
        closeConnections: Bool,
        completion: ((Bool) -> Void)? = nil
    ) {
        outboundModeRequestSequence &+= 1
        let request = OutboundModeChangeRequest(
            id: outboundModeRequestSequence,
            mode: mode,
            source: source,
            closeConnections: closeConnections,
            completion: completion
        )
        latestOutboundModeRequestID = request.id
        outboundModeChangeQueue.append(request)
        Logger.log(
            "Queued outbound mode change #\(request.id): " +
                "source=\(source.rawValue) mode=\(mode.rawValue)"
        )
        processNextOutboundModeChange()
    }

    private func processNextOutboundModeChange() {
        guard !isOutboundModeChangeInFlight,
              !outboundModeChangeQueue.isEmpty
        else {
            return
        }

        let request = outboundModeChangeQueue.removeFirst()
        isOutboundModeChangeInFlight = true
        ApiRequest.updateOutBoundMode(mode: request.mode) { [weak self] success in
            DispatchQueue.main.async {
                self?.finishOutboundModeChange(request, success: success)
            }
        }
    }

    private func finishOutboundModeChange(
        _ request: OutboundModeChangeRequest,
        success: Bool
    ) {
        isOutboundModeChangeInFlight = false

        guard request.id == latestOutboundModeRequestID,
              outboundModeChangeQueue.isEmpty
        else {
            Logger.log(
                "Finished superseded outbound mode change #\(request.id): " +
                    "source=\(request.source.rawValue) mode=\(request.mode.rawValue) " +
                    "success=\(success)",
                level: success ? .debug : .warning
            )
            request.completion?(success)
            processNextOutboundModeChange()
            return
        }

        if success {
            if claudeLockChange == nil { ConfigManager.selectOutBoundMode = request.mode }
            let config = ConfigManager.shared.currentConfig?.copy()
            config?.mode = request.mode
            ConfigManager.shared.currentConfig = config
            desiredOutboundMode = nil
            pendingOutboundModeVerification = (
                requestID: request.id,
                mode: request.mode,
                source: request.source
            )
            if request.closeConnections {
                ConnectionManager.closeAllConnection()
            }
            Logger.log(
                "Core accepted outbound mode change #\(request.id): " +
                    "source=\(request.source.rawValue) mode=\(request.mode.rawValue)"
            )
            MenuItemFactory.recreateProxyMenuItems()
        } else {
            desiredOutboundMode = nil
            pendingOutboundModeVerification = nil
            Logger.log(
                "Outbound mode change failed #\(request.id): " +
                    "source=\(request.source.rawValue) mode=\(request.mode.rawValue)",
                level: .error
            )
            notifyOutboundModeChangeFailure(mode: request.mode)
        }

        request.completion?(success)
        syncConfig()
    }

    private func notifyOutboundModeChangeFailure(mode: ClashProxyMode) {
        let format = NSLocalizedString(
            "Could not switch to %@. ClashFX kept the core's current proxy mode.",
            comment: ""
        )
        NSUserNotificationCenter.default.post(
            title: NSLocalizedString("Proxy Mode", comment: ""),
            info: String(format: format, mode.name),
            identifier: "outboundModeChangeFailure",
            notiOnly: false
        )
    }

    @IBAction func actionShowNetSpeedIndicator(_ sender: NSMenuItem) {
        ConfigManager.shared.showNetSpeedIndicator = !(sender.state == .on)
    }

    @IBAction func actionSetSystemProxy(_ sender: Any?) {
        guard ownsRuntimeControl, claudeLockChange == nil, !isConfigUpdating,
              !isEnhancedModeTransitionInProgress, !userSystemProxyChangeInProgress else { return }
        if systemProxyAutoRecovery.isSuspended, ConfigManager.shared.proxyPortAutoSet,
           !ConfigManager.shared.proxyShouldPaused.value {
            resetSystemProxyAutoRecovery()
            wakeSystemProxyRecoveryRequested = true
            requestSystemProxyAutoRecovery()
            return
        }
        let wouldDisable = ConfigManager.shared.proxyPortAutoSet &&
            !ConfigManager.shared.isProxySetByOtherVariable.value
        guard !Settings.claudeProxyLockEnabled || !wouldDisable else {
            presentClaudeProxyLockProtectionNotice()
            return
        }
        if ConfigManager.shared.proxyPortAutoSet && ConfigManager.shared.proxyShouldPaused.value {
            disableSystemProxyFromUserAction()
        } else if ConfigManager.shared.isProxySetByOtherVariable.value {
            enableSystemProxyFromUserAction(replacingExternalProxy: true)
        } else if ConfigManager.shared.proxyPortAutoSet {
            disableSystemProxyFromUserAction()
        } else {
            enableSystemProxyFromUserAction()
        }
    }

    private func enableSystemProxyFromUserAction(replacingExternalProxy: Bool = false) {
        userSystemProxyChangeInProgress = true
        resetSystemProxyAutoRecovery()
        let config = ConfigManager.shared.currentConfig
        SystemProxyManager.shared.enableProxy(
            port: config?.usedHttpPort ?? 0,
            socksPort: config?.usedSocksPort ?? 0,
            replacingExternalProxy: replacingExternalProxy
        ) { [weak self] success in
            guard let self else { return }
            self.userSystemProxyChangeInProgress = false
            if success { ConfigManager.shared.proxyPortAutoSet = true }
            self.requestSystemProxyAutoRecovery()
        }
    }

    private func disableSystemProxyFromUserAction() {
        userSystemProxyChangeInProgress = true
        systemProxyAutoRecovery.cancel()
        wakeSystemProxyRecoveryRequested = false
        SystemProxyManager.shared.disableProxy(result: { [weak self] success in
            guard let self else { return }
            self.userSystemProxyChangeInProgress = false
            if success { ConfigManager.shared.proxyPortAutoSet = false }
            self.requestSystemProxyAutoRecovery()
        })
    }

    @IBAction func actionCopyExportCommand(_ sender: NSMenuItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let port = ConfigManager.shared.currentConfig?.usedHttpPort ?? 0
        let socksport = ConfigManager.shared.currentConfig?.usedSocksPort ?? 0
        let localhost = "127.0.0.1"
        let isLocalhostCopy = sender == copyExportCommandMenuItem
        let ip = isLocalhostCopy ? localhost :
            NetworkChangeNotifier.getPrimaryIPAddress() ?? localhost
        pasteboard.setString("export https_proxy=http://\(ip):\(port) http_proxy=http://\(ip):\(port) all_proxy=socks5://\(ip):\(socksport)", forType: .string)
    }

    @IBAction func actionSpeedTest(_ sender: Any) {
        runSpeedTest(
            benchmarkURL: Settings.benchMarkUrl,
            timeout: Settings.benchmarkMode.timeoutMilliseconds,
            showNotifications: true
        )
    }

    private func runSpeedTest(benchmarkURL: String,
                              timeout: Int,
                              showNotifications: Bool) {
        guard let session = beginSpeedTest(showNotifications: showNotifications) else {
            return
        }
        let presentationSessionIdentifier = UUID()

        ApiRequest.getMergedProxyData(session: session, timeout: 10) { [weak self] resp in
            DispatchQueue.main.async {
                guard let self,
                      !session.isCancelled,
                      self.isActiveBenchmarkSession(session) else {
                    self?.finishSpeedTest(
                        session: session,
                        showNotifications: false
                    )
                    return
                }
                guard let resp else {
                    self.finishSpeedTest(session: session, showNotifications: false)
                    if showNotifications {
                        NSUserNotificationCenter.default.post(
                            title: NSLocalizedString("Benchmark", comment: ""),
                            info: NSLocalizedString("Proxy core unavailable. Please try again shortly.", comment: "")
                        )
                    }
                    return
                }

                ApiRequest.benchmarkLeafProxies(
                    in: resp,
                    benchmarkURL: benchmarkURL,
                    timeout: timeout,
                    session: session,
                    result: { [weak self] result in
                        DispatchQueue.main.async {
                            guard let self,
                                  !session.isCancelled,
                                  self.isActiveBenchmarkSession(session) else { return }
                            guard result.outcome != .cancelled else { return }
                            let state = result.outcome.rowState(name: result.identity.proxyName)
                            GlobalLeafBenchmarkPresentationStore.publish(
                                GlobalLeafBenchmarkPresentation(
                                    identity: result.identity,
                                    benchmarkURL: result.benchmarkURL,
                                    sessionIdentifier: presentationSessionIdentifier,
                                    rowState: state
                                )
                            )
                        }
                    },
                    completion: { [weak self] in
                        DispatchQueue.main.async {
                            guard let self,
                                  self.isActiveBenchmarkSession(session) else { return }
                            self.finishSpeedTest(
                                session: session,
                                showNotifications: showNotifications
                            )
                        }
                    }
                )
            }
        }
    }

    func beginSpeedTest(showNotifications: Bool) -> ApiRequest.BenchmarkSession? {
        guard ownsRuntimeControl, !isTerminating, !isRestarting,
              ConfigManager.shared.isRunning || RemoteControlManager.selectConfig != nil,
              !isConfigUpdating, !isConfigUpdateQueued, !isRestoringProxySelection, !isEnhancedModeTransitionInProgress,
              !isOutboundModeChangeInFlight, outboundModeChangeQueue.isEmpty,
              !ProxyGroupSelectionController.isAnyOperationInProgress else {
            Logger.log(
                "Benchmark blocked while the proxy core is changing",
                level: .warning
            )
            if showNotifications {
                NSUserNotificationCenter.default.post(
                    title: NSLocalizedString("Benchmark", comment: ""),
                    info: NSLocalizedString("Proxy core is changing. Please try again shortly.", comment: "")
                )
            }
            return nil
        }
        guard !isSpeedTesting else {
            if showNotifications {
                NSUserNotificationCenter.default.postSpeedTestingNotice()
            }
            return nil
        }

        ProxyGroupSpeedTestMenuItem.clearBenchmarkCancellationFeedback()
        let session = ApiRequest.BenchmarkSession()
        activeBenchmarkSession = session
        isSpeedTesting = true
        if showNotifications {
            NSUserNotificationCenter.default.postSpeedTestBeginNotice()
        }
        return session
    }

    func finishSpeedTest(
        session: ApiRequest.BenchmarkSession,
        showNotifications: Bool,
        cancelled: Bool = false,
        refreshMenu: Bool = true
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard activeBenchmarkSession === session else { return }
        if cancelled {
            session.cancel()
        }
        activeBenchmarkSession = nil
        isSpeedTesting = false
        session.terminate()
        if refreshMenu {
            MenuItemFactory.refreshExistingMenuItems()
        }
        if showNotifications, !session.isCancelled {
            NSUserNotificationCenter.default.postSpeedTestFinishNotice()
        }
    }

    func isActiveBenchmarkSession(_ session: ApiRequest.BenchmarkSession) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        return activeBenchmarkSession === session
    }

    func cancelActiveSpeedTest(reason: String, refreshMenu: Bool = true) {
        guard let session = activeBenchmarkSession else { return }
        Logger.log(
            "Cancelling active benchmark before \(reason)",
            level: .warning
        )
        ProxyGroupSpeedTestMenuItem.showBenchmarkCancellation(session: session, reason: reason)
        finishSpeedTest(
            session: session,
            showNotifications: false,
            cancelled: true,
            refreshMenu: refreshMenu
        )
    }

    @IBAction func actionUpdateExternalResource(_ sender: Any) {
        UpdateExternalResourceAction.run()
    }

    @IBAction func actionQuit(_ sender: Any) {
        NSApplication.shared.terminate(self)
    }

    @IBAction func actionRestart(_ sender: Any) {
        restartApp()
    }

    @IBAction func actionMoreSetting(_ sender: Any) {
        DispatchQueue.main.async {
            ClashWindowController<SettingsSidebarViewController>.create().showWindow(sender)
        }
    }

    // MARK: - Language

    private static let supportedLanguages: [(code: String, nativeName: String)] = [
        ("", NSLocalizedString("Follow System", comment: "")),
        ("en", "English"),
        ("zh-Hans", "简体中文"),
        ("zh-Hant", "繁體中文"),
        ("ja", "日本語"),
        ("ru", "Русский")
    ]

    func setupLanguageMenu() {
        let langItem = NSMenuItem()
        langItem.title = NSLocalizedString("Language", comment: "")

        let submenu = NSMenu()
        for lang in Self.supportedLanguages {
            let item = NSMenuItem(
                title: lang.nativeName,
                action: #selector(actionSelectLanguage(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = lang.code
            item.state = Settings.appLanguage == lang.code ? .on : .off
            submenu.addItem(item)
            if lang.code.isEmpty {
                submenu.addItem(.separator())
            }
        }
        langItem.submenu = submenu

        if let settingsIndex = statusMenu.items.firstIndex(where: { $0.action == #selector(actionMoreSetting(_:)) }) {
            statusMenu.insertItem(langItem, at: settingsIndex + 1)
            langMenuItem = langItem
        }
    }

    @objc func actionSelectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String,
              code != Settings.appLanguage else { return }

        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Language", comment: "")
        alert.informativeText = NSLocalizedString("Language change requires restart", comment: "")
        alert.addButton(withTitle: NSLocalizedString("Restart Now", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))

        if alert.runModal() == .alertFirstButtonReturn {
            Settings.appLanguage = code
            if code.isEmpty {
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            } else {
                UserDefaults.standard.set([code], forKey: "AppleLanguages")
            }
            UserDefaults.standard.synchronize()
            restartApp()
        }
    }

    private func restartApp() {
        guard ownsRuntimeControl, !isRestarting else { return }
        guard !isConfigUpdating, !isConfigUpdateQueued, !runtimeConfigTransactions.isBusy else {
            Logger.log("[Runtime Checkpoint] stage=restart outcome=blocked reason=config_transaction_in_progress", level: .warning)
            NSUserNotificationCenter.default.postConfigErrorNotice(msg: NSLocalizedString(
                "Configuration is switching. Retry restarting after it finishes.", comment: ""
            ))
            return
        }
        if !ConfigManager.shared.isEnhancedModeActive, ConfigManager.shared.isRunning,
           !isEnhancedModeTransitionInProgress, RemoteControlManager.selectConfig == nil {
            // Freeze only a live local built-in profile. A handoff may already
            // have suspended its listeners; preserve its earlier checkpoint.
            captureBuiltInRecoveryCheckpoint()
        }
        isRestarting = true
        clearRuntimeTransitionStatus()
        cancelDeferredConfigUpdate(reason: "Config update cancelled: application restart")
        invalidateProxyInteractionScope(reason: "application restart")
        let path = Bundle.main.bundlePath
        let processIdentifier = ProcessInfo.processInfo.processIdentifier
        let wasEnhancedModeActive = ConfigManager.shared.isEnhancedModeActive

        if let item = statusItem, item.menu != nil {
            let restartingMenu = NSMenu()
            let restartingItem = NSMenuItem(
                title: NSLocalizedString("Restarting…", comment: ""),
                action: nil,
                keyEquivalent: ""
            )
            restartingItem.isEnabled = false
            restartingMenu.addItem(restartingItem)
            item.menu = restartingMenu
        }

        let launchAfterOldProcessExits: () -> Void = {
            clashPauseCallbacks()
            clashSuspendCore()

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = [
                "-c",
                "while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open \"$2\"",
                "clashfx-relaunch",
                String(processIdentifier),
                path
            ]
            do {
                try task.run()
                Logger.log(
                    "ClashFX restart: listeners released; replacement waits for PID \(processIdentifier) to exit"
                )
                NSApp.terminate(nil)
            } catch {
                Logger.log(
                    "ClashFX restart: failed to start relaunch helper: \(error.localizedDescription)",
                    level: .error
                )
                self.isRestarting = false
                self.statusItem.menu = self.statusMenu
                if let resumeError = self.checkedResumeBuiltInCore() {
                    ConfigManager.shared.isRunning = false
                    ConfigManager.shared.isEnhancedModeActive = false
                    self.refreshStatusItemViewStatus()
                    Logger.log(
                        "ClashFX restart recovery could not start the built-in core: \(resumeError)",
                        level: .error
                    )
                    NSAlert.alert(with: "\(error.localizedDescription); built-in core recovery failed: \(resumeError)")
                    return
                }
                clashResumeCallbacks()
                ConfigManager.shared.isRunning = true
                if wasEnhancedModeActive, Settings.enhancedMode {
                    self.restoreEnhancedModeIfNeeded()
                }
                NSAlert.alert(with: error.localizedDescription)
            }
        }

        if ConfigManager.shared.isEnhancedModeActive {
            Logger.log("ClashFX restart: cleaning Enhanced Mode before relaunch")
            cleanupEnhancedModeForTermination { error in
                guard let error else {
                    launchAfterOldProcessExits()
                    return
                }
                self.isRestarting = false
                self.statusItem.menu = self.statusMenu
                Logger.log(
                    "ClashFX restart aborted because external core exit was not confirmed: \(error)",
                    level: .error
                )
                NSAlert.alert(with: "Restart aborted because the external core is still unconfirmed: \(error)")
            }
        } else {
            launchAfterOldProcessExits()
        }
    }
}

// MARK: Streaming Info

extension AppDelegate: ApiRequestStreamDelegate {
    func didUpdateTraffic(up: Int, down: Int) {
        let (trafficBytes, overflow) = max(0, up).addingReportingOverflow(max(0, down))
        latestTrafficBytesPerSecond = overflow ? Int.max : trafficBytes
        latestTrafficUpdateTime = Date()
        statusItemView.updateSpeedLabel(up: up, down: down)
    }

    func didGetLog(log: String, level: String) {
        let clashLevel = ClashLogLevel(rawValue: level) ?? .unknow
        if let recoveryReason = Logger.logCore(log, level: clashLevel) {
            recoverFromCoreLogFailure(recoveryReason)
        }
    }
}

// MARK: Help actions

extension AppDelegate {
    @IBAction func actionShowLog(_ sender: Any?) {
        NSWorkspace.shared.openFile(Logger.shared.logFilePath())
    }
}

// MARK: Config actions

extension AppDelegate {
    func setupConfigEditorMenuItem() {
        guard let configMenu = configSeparatorLine.menu else { return }
        let editorItem = NSMenuItem(
            title: NSLocalizedString("Config Editor", comment: ""),
            action: #selector(actionOpenConfigEditor(_:)),
            keyEquivalent: "e"
        )
        editorItem.target = self
        if let separatorIndex = configMenu.items.firstIndex(of: configSeparatorLine) {
            configMenu.insertItem(editorItem, at: separatorIndex + 1)
            configEditorMenuItem = editorItem
        }
    }

    func setupProfileMixinMenuItem() {
        guard let configMenu = configSeparatorLine.menu else { return }
        let item = NSMenuItem(
            title: NSLocalizedString("Config Patch (Profile Mixin)", comment: ""),
            action: #selector(actionOpenProfileMixinEditor(_:)),
            keyEquivalent: ""
        )
        item.target = self
        if let editorItem = configEditorMenuItem,
           let editorIndex = configMenu.items.firstIndex(of: editorItem) {
            configMenu.insertItem(item, at: editorIndex + 1)
        } else if let separatorIndex = configMenu.items.firstIndex(of: configSeparatorLine) {
            configMenu.insertItem(item, at: separatorIndex + 1)
        }
        profileMixinMenuItem = item
    }

    @objc func actionOpenConfigEditor(_ sender: Any) {
        ConfigEditorWindowController.show()
    }

    @objc func actionOpenProfileMixinEditor(_ sender: Any) {
        if !FileManager.default.fileExists(atPath: Paths.profileMixinPath) {
            let template = """
            # Profile Mixin is merged into the selected profile at runtime.
            # Example:
            # proxy-groups:
            #   - name: Auto 1x
            #     type: url-test
            #     use:
            #       - ProviderName
            #
            # Rules can be inserted before or after the selected profile's rules:
            # profile:
            #   prepend-rules:
            #     - "DOMAIN-SUFFIX,example.com,DIRECT"
            #   append-rules:
            #     - "MATCH,Proxy"
            #
            # PROCESS-NAME and PROCESS-PATH rules require Enhanced Mode (TUN).

            """
            try? template.write(toFile: Paths.profileMixinPath, atomically: true, encoding: .utf8)
        }
        ConfigEditorWindowController.show(configPath: Paths.profileMixinPath)
    }

    @IBAction func openConfigFolder(_ sender: Any) {
        if ICloudManager.shared.useiCloud.value {
            ICloudManager.shared.getUrl {
                url in
                if let url = url {
                    NSWorkspace.shared.open(url)
                }
            }
        } else {
            NSWorkspace.shared.openFile(kConfigFolderPath)
        }
    }

    @IBAction func actionUpdateConfig(_ sender: AnyObject) {
        updateConfig()
    }

    @IBAction func actionSetLogLevel(_ sender: NSMenuItem) {
        let level = ClashLogLevel(rawValue: sender.title.lowercased()) ?? .unknow
        ConfigManager.selectLoggingApiLevel = level
        dynamicLogLevel = level.toDDLogLevel()
        updateLoggingLevel()
        resetStreamApi()
    }

    @IBAction func actionAutoUpdateRemoteConfig(_ sender: Any) {
        RemoteConfigManager.autoUpdateEnable = !RemoteConfigManager.autoUpdateEnable
        remoteConfigAutoupdateMenuItem.state = RemoteConfigManager.autoUpdateEnable ? .on : .off
    }

    @IBAction func actionUpdateRemoteConfig(_ sender: Any) {
        RemoteConfigManager.shared.updateCheck(ignoreTimeLimit: true, showNotification: true)
    }

    @IBAction func actionSetUpdateInterval(_ sender: Any) {
        RemoteConfigManager.showAdd()
    }
}

extension AppDelegate {
    func failLaunchProtect() {
        #if DEBUG
            return
        #else
            UserDefaults.standard.register(defaults: ["NSApplicationCrashOnExceptions": false])
            let x = UserDefaults.standard
            var launch_fail_times = 0
            if let xx = x.object(forKey: "launch_fail_times") as? Int { launch_fail_times = xx }
            launch_fail_times += 1
            x.set(launch_fail_times, forKey: "launch_fail_times")
            if launch_fail_times > 3 {
                // 发生连续崩溃
                ConfigFileManager.backupAndRemoveConfigFile()
                try? FileManager.default.removeItem(atPath: kConfigFolderPath + "Country.mmdb")
                if let domain = Bundle.main.bundleIdentifier {
                    UserDefaults.standard.removePersistentDomain(forName: domain)
                    UserDefaults.standard.synchronize()
                }
                NSUserNotificationCenter.default.post(title: "Fail on launch protect", info: "You origin Config has been renamed", notiOnly: false)
            }
            DispatchQueue.global().asyncAfter(deadline: DispatchTime.now() + Double(Int64(5 * Double(NSEC_PER_SEC))) / Double(NSEC_PER_SEC)) {
                x.set(0, forKey: "launch_fail_times")
            }
        #endif
    }
}

// MARK: Memory

extension AppDelegate {
    func selectProxyGroupWithMemory(completion: ((Bool) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard selectionMemoryRestoration == nil, !isTerminating, !isRestarting else {
            completion?(false)
            return
        }
        let configName = ConfigManager.selectConfigName
        let generation = proxySelectionGeneration
        let apiURL = ConfigManager.apiUrl
        let remoteID = RemoteControlManager.selectConfig?.uuid
        let records = ConfigManager.selectedProxyRecords.filter { $0.config == configName }
            .map { ProxySelectionMemoryRestorationController.Record(group: $0.group, name: $0.selected) }
        let isCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.isTerminating && !self.isRestarting && self.claudeLockChange == nil &&
                self.proxySelectionGeneration == generation && ConfigManager.selectConfigName == configName &&
                ConfigManager.apiUrl == apiURL && RemoteControlManager.selectConfig?.uuid == remoteID
        }
        let restoration = ProxySelectionMemoryRestorationController(dependencies: .init(
            isCurrent: isCurrent,
            refresh: { done in
                let session = ApiRequest.BenchmarkSession()
                ApiRequest.getMergedProxyData(session: session, timeout: 10) { snapshot in
                    session.terminate()
                    done(snapshot)
                }
            },
            select: { group, name, done in
                ApiRequest.updateProxyGroup(group: group, selectProxy: name, callback: done)
            }
        ))
        selectionMemoryRestoration = restoration
        restoration.restore(records: records) { [weak self, weak restoration] didRestore in
            guard let self else { return }
            if self.selectionMemoryRestoration === restoration { self.selectionMemoryRestoration = nil }
            if didRestore, isCurrent() { ConnectionManager.closeAllConnection() }
            completion?(didRestore && isCurrent())
        }
    }

    func removeUnExistProxyGroups() {
        let action: (([String]) -> Void) = { list in
            let unexists = ConfigManager.selectedProxyRecords.filter {
                !list.contains($0.config)
            }
            ConfigManager.selectedProxyRecords.removeAll {
                unexists.contains($0)
            }
        }

        if ICloudManager.shared.useiCloud.value {
            ICloudManager.shared.getConfigFilesList { list in
                action(list)
            }
        } else {
            let list = ConfigManager.getConfigFilesList()
            action(list)
        }
    }

    func selectOutBoundModeWithMenory() {
        restoreSelectedOutboundModeAfterCoreChange()
    }

    private func restoreSelectedOutboundModeAfterCoreChange(completion: (() -> Void)? = nil) {
        let mode = claudeLockChange?.runtimeSettings.mode ?? desiredOutboundMode ?? ConfigManager.selectOutBoundMode
        enqueueOutboundModeChange(
            mode: mode,
            source: .configReload,
            closeConnections: true
        ) { _ in
            completion?()
        }
    }

    func selectAllowLanWithMenory() {
        let scope = runtimeConfigurationScope
        ApiRequest.updateAllowLan(allow: ConfigManager.allowConnectFromLan) { [weak self] succeeded in
            guard let self, self.runtimeConfigurationScope == scope else { return }
            if !succeeded { self.isCoreConfigSnapshotVerified = false }
            self.syncConfig()
        }
    }

    func hasMenuSelected() -> Bool {
        if #available(macOS 11, *) {
            return statusMenu.items.contains { $0.state == .on }
        } else {
            return true
        }
    }
}

// MARK: NSMenuDelegate

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        KeyboardShortCutManager.statusMenuWillOpen()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        ensureMenuTargets(in: menu)
        MenuItemFactory.refreshExistingMenuItems()
        updateConfigFiles()
        refreshSubscriptionStatusMenuItem()
        syncConfig()
        NotificationCenter.default.post(name: .proxyMeneViewShowLeftPadding,
                                        object: nil,
                                        userInfo: ["show": hasMenuSelected()])
    }

    private func ensureMenuTargets(in menu: NSMenu) {
        for item in menu.items {
            if item.action != nil, item.target == nil {
                item.target = self
            }
            if let submenu = item.submenu {
                ensureMenuTargets(in: submenu)
            }
        }
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for element in menu.items {
            (element.view as? ProxyGroupMenuHighlightDelegate)?.highlight(item: item)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        for element in menu.items {
            (element.view as? ProxyGroupMenuHighlightDelegate)?.highlight(item: nil)
        }
        if menu === statusMenu {
            KeyboardShortCutManager.statusMenuDidClose()
        }
    }
}

// MARK: NSMenuItemValidation

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }

        if action == #selector(actionSingleNodeDiagnostic(_:)) {
            return ownsRuntimeControl && ConfigManager.shared.isRunning && !isConfigUpdating && !isConfigUpdateQueued && !isRestoringProxySelection && !isSpeedTesting
                && !isEnhancedModeTransitionInProgress && !isTerminating && !isRestarting
                && !ProxyGroupSelectionController.isAnyOperationInProgress
        }

        if action == #selector(showClaudeProxyLockSettings(_:)) {
            return ownsRuntimeControl && !isEnhancedModeTransitionInProgress && !isConfigUpdating &&
                !isConfigUpdateQueued && !userSystemProxyChangeInProgress &&
                !ProxyGroupSelectionController.isAnyOperationInProgress &&
                !isTerminating && !isRestarting && RemoteControlManager.selectConfig == nil
        }
        if claudeLockChange != nil {
            let blockedDuringLock: Set<Selector> = [
                #selector(actionSetSystemProxy(_:)), #selector(actionTurnOffAllProxyModes(_:)),
                #selector(actionSwitchProxyMode(_:)), #selector(actionAllowFromLan(_:)),
                #selector(actionToggleBypassChineseApps(_:)), #selector(actionUpdateConfig(_:))
            ]
            if blockedDuringLock.contains(action) { return false }
        }

        // Bypass Common Chinese Apps relies on PROCESS-NAME rules,
        // which only resolve under Enhanced Mode (TUN). In Rule mode
        // mihomo cannot see the originating process, so the toggle is
        // a no-op there. Disable it and surface the reason via tooltip.
        if action == #selector(actionToggleBypassChineseApps(_:)) {
            return Settings.enhancedMode
        }

        if action == #selector(actionToggleEnhancedMode(_:)) {
            return EnhancedModeMenuAvailabilityPolicy.shouldEnableToggle(
                isTransitioning: isEnhancedModeTransitionInProgress,
                isTerminating: isTerminating,
                isRestarting: isRestarting,
                coreIsRunning: ConfigManager.shared.isRunning,
                ownershipRetryAvailable: enhancedModeOwnershipBlock != nil,
                startupCleanupRetryAvailable: startupCoreHandoffRetryAvailable,
                builtInResumeRetryAvailable: isBuiltInCoreResumeRetryAvailable,
                automaticRecoveryRetryAvailable: automaticRecoverySelections != nil || automaticRecoveryNeedsRetry
            )
        }

        // When an External Control instance is selected, local-only
        // actions don't apply to the remote core.
        if RemoteControlManager.selectConfig != nil {
            let disabledInRemoteMode: Set<Selector> = [
                #selector(actionSetSystemProxy(_:)),
                #selector(actionTurnOffAllProxyModes(_:)),
                #selector(actionCopyExportCommand(_:))
            ]
            if disabledInRemoteMode.contains(action) {
                return false
            }
        }

        if action == #selector(actionTurnOffAllProxyModes(_:)) {
            return ConfigManager.shared.proxyPortAutoSet || Settings.enhancedMode || ConfigManager.shared.isEnhancedModeActive
        }

        return true
    }
}

// MARK: URL Scheme

extension AppDelegate {
    @objc func handleURL(event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard ownsRuntimeControl else { return }
        guard let url = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else {
            return
        }

        guard let components = URLComponents(string: url),
              let scheme = components.scheme,
              scheme.hasPrefix("clash"),
              let host = components.host
        else { return }

        if host == "install-config" {
            guard let url = components.queryItems?.first(where: { item in
                item.name == "url"
            })?.value else { return }

            var userInfo = ["url": url]
            if let name = components.queryItems?.first(where: { item in
                item.name == "name"
            })?.value {
                userInfo["name"] = name
            }

            remoteConfigAutoupdateMenuItem.menu?.performActionForItem(at: 0)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NotificationCenter.default.post(name: Notification.Name(rawValue: "didGetUrl"), object: nil, userInfo: userInfo)
            }
        } else if host == "update-config" {
            updateConfig()
        }
    }
}

// MARK: Tray Menu Visibility

extension AppDelegate {
    @objc func onTrayMenuSettingsChanged() {
        applyTrayMenuVisibility()
        refreshSubscriptionStatusMenuItem()
    }

    /// Hides or shows dynamic config-switch items and the separator that follows them.
    private func applyConfigSwitcherVisibility(showConfigSwitcher: Bool) {
        guard let menu = configSeparatorLine.menu,
              let lineIndex = menu.items.firstIndex(of: configSeparatorLine) else { return }
        for i in 0 ..< lineIndex {
            menu.items[i].isHidden = !showConfigSwitcher
        }
        configSeparatorLine.isHidden = !showConfigSwitcher || lineIndex == 0
    }

    func applyTrayMenuVisibility() {
        // Proxy Mode (single item)
        proxyModeMenuItem.isHidden = !Settings.trayMenuShowProxyMode

        // Node Switch: hide/show proxy group items that sit between the two separators
        let nodeHidden = !Settings.trayMenuShowNodeSwitch
        if let topIdx = statusMenu.items.firstIndex(of: separatorLineTop),
           let endIdx = statusMenu.items.firstIndex(of: sepatatorLineEndProxySelect) {
            let hasItems = endIdx > topIdx + 1
            for i in (topIdx + 1) ..< endIdx {
                statusMenu.items[i].isHidden = nodeHidden
            }
            sepatatorLineEndProxySelect.isHidden = !hasItems || nodeHidden
        }

        // Proxy Actions group
        let showProxyActions = Settings.trayMenuShowProxyActions
        turnOffProxyMenuItem?.isHidden = !(showProxyActions && Settings.trayMenuShowTurnOffProxy)
        proxySettingMenuItem.isHidden = !(showProxyActions && Settings.trayMenuShowSystemProxy)
        enhancedModeMenuItem.isHidden = !(showProxyActions && Settings.trayMenuShowEnhancedMode)
        advancedTunMenuItem?.isHidden = !(showProxyActions && Settings.trayMenuShowAdvancedTun)
        bypassChineseAppsMenuItem?.isHidden = !(showProxyActions && Settings.trayMenuShowBypassChineseApps)
        let showCopy = showProxyActions && Settings.trayMenuShowCopyShellCmd
        copyExportCommandMenuItem.isHidden = !showCopy
        copyExportCommandExternalMenuItem.isHidden = !showCopy
        let anyProxyAction = showProxyActions && (Settings.trayMenuShowTurnOffProxy || Settings.trayMenuShowSystemProxy || Settings.trayMenuShowEnhancedMode || Settings.trayMenuShowAdvancedTun || Settings.trayMenuShowBypassChineseApps || Settings.trayMenuShowCopyShellCmd)
        proxyActionsSeparator.isHidden = !anyProxyAction

        // General Settings group
        let showGeneral = Settings.trayMenuShowGeneralSettings
        autoStartMenuItem.isHidden = !(showGeneral && Settings.trayMenuShowStartAtLogin)
        showNetSpeedIndicatorMenuItem.isHidden = !(showGeneral && Settings.trayMenuShowNetSpeed)
        allowFromLanMenuItem.isHidden = !(showGeneral && Settings.trayMenuShowAllowLan)
        let anyGeneral = showGeneral && (Settings.trayMenuShowStartAtLogin || Settings.trayMenuShowNetSpeed || Settings.trayMenuShowAllowLan)
        generalSettingsSeparator.isHidden = !anyGeneral

        // Tools group
        let showTools = Settings.trayMenuShowTools
        benchmarkMenuItem.isHidden = !(showTools && Settings.trayMenuShowBenchmark)
        if #available(macOS 10.15, *) {
            dashboardMenuItem.isHidden = !(showTools && Settings.trayMenuShowDashboard)
            connectionsMenuItem.isHidden = !(showTools && Settings.trayMenuShowConnections)
            let anyTools = showTools && (Settings.trayMenuShowBenchmark || Settings.trayMenuShowDashboard || Settings.trayMenuShowConnections)
            toolsSeparator.isHidden = !anyTools
        } else {
            toolsSeparator.isHidden = !(showTools && Settings.trayMenuShowBenchmark)
        }

        // Configs group
        let showConfigs = Settings.trayMenuShowConfigs
        let anyConfigChild = Settings.trayMenuShowConfigSwitcher
            || Settings.trayMenuShowConfigEditor
            || Settings.trayMenuShowProfileMixin
            || Settings.trayMenuShowOpenConfigFolder
            || Settings.trayMenuShowReloadConfig
            || Settings.trayMenuShowUpdateExternal
            || Settings.trayMenuShowRemoteConfig
            || Settings.trayMenuShowRemoteController
        configsMenuItem.isHidden = !(showConfigs && anyConfigChild)
        configEditorMenuItem?.isHidden = !(showConfigs && Settings.trayMenuShowConfigEditor)
        profileMixinMenuItem?.isHidden = !(showConfigs && Settings.trayMenuShowProfileMixin)
        openConfigFolderMenuItem.isHidden = !(showConfigs && Settings.trayMenuShowOpenConfigFolder)
        reloadConfigMenuItem.isHidden = !(showConfigs && Settings.trayMenuShowReloadConfig)
        updateExternalResourceMenuItem.isHidden = !(showConfigs && Settings.trayMenuShowUpdateExternal)
        remoteConfigMenuItem.isHidden = !(showConfigs && Settings.trayMenuShowRemoteConfig)
        remoteControllerMenuItem.isHidden = !(showConfigs && Settings.trayMenuShowRemoteController)

        let hasCurrentConfigActions = Settings.trayMenuShowConfigEditor
            || Settings.trayMenuShowProfileMixin
            || Settings.trayMenuShowOpenConfigFolder
            || Settings.trayMenuShowReloadConfig
        let hasRemoteResourceActions = Settings.trayMenuShowUpdateExternal
            || Settings.trayMenuShowRemoteConfig
        configRemoteResourcesSeparator.isHidden = !(showConfigs && hasCurrentConfigActions && hasRemoteResourceActions)

        // Dynamic config switch items (at top of Configs submenu, before configSeparatorLine)
        applyConfigSwitcherVisibility(showConfigSwitcher: showConfigs && Settings.trayMenuShowConfigSwitcher)

        // Language (single item, added dynamically)
        langMenuItem?.isHidden = !Settings.trayMenuShowLanguage

        // Help group
        let showHelp = Settings.trayMenuShowHelp
        let feedbackVisible = showHelp && Settings.trayMenuShowFeedback && labFeedbackMenuItem != nil
        let copyDiagVisible = showHelp && Settings.trayMenuShowCopyDiagnostic && labCopyDiagMenuItem != nil
        let crashLogsVisible = showHelp && Settings.trayMenuShowCrashLogs && labCrashLogsMenuItem != nil
        let rollbackVisible = showHelp && Settings.trayMenuShowRollback && labRollbackMenuItem != nil
        let anyLabHelpChild = feedbackVisible || copyDiagVisible || crashLogsVisible || rollbackVisible
        let anyHelpChild = Settings.trayMenuShowAbout || Settings.trayMenuShowCheckUpdate || Settings.trayMenuShowLogLevel || Settings.trayMenuShowShowLog || Settings.trayMenuShowPorts || anyLabHelpChild
        helpMenuItem.isHidden = !(showHelp && anyHelpChild)
        aboutMenuItem.isHidden = !(showHelp && Settings.trayMenuShowAbout)
        checkForUpdateMenuItem.isHidden = !(showHelp && Settings.trayMenuShowCheckUpdate)
        logLevelMenuItem.isHidden = !(showHelp && Settings.trayMenuShowLogLevel)
        showLogMenuItem.isHidden = !(showHelp && Settings.trayMenuShowShowLog)
        portsMenuItem.isHidden = !(showHelp && Settings.trayMenuShowPorts)
        labFeedbackMenuItem?.isHidden = !feedbackVisible
        labCopyDiagMenuItem?.isHidden = !copyDiagVisible
        labCrashLogsMenuItem?.isHidden = !crashLogsVisible
        labRollbackMenuItem?.isHidden = !rollbackVisible
        labHelpSeparator?.isHidden = !anyLabHelpChild
    }
}
