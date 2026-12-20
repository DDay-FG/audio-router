import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import OSLog

private let kBundleIdentifier = "io.github.ddayfg.audiorouter"
private let kAggregatePrefix = "\(kBundleIdentifier).agg."

struct AudioFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else {
        throw AudioFailure(message: "\(operation) failed (\(status)).")
    }
}

func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
}

func number<T: BitwiseCopyable>(
    _ id: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ initial: T,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) throws -> T {
    var a = address(selector, scope)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    try check(AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value), "Read audio property")
    return value
}

func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
    var a = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    try check(AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value), "Read audio name")
    guard let value else { throw AudioFailure(message: "Audio device name is missing.") }
    return value.takeRetainedValue() as String
}

func objects(
    _ id: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) throws -> [AudioObjectID] {
    var a = address(selector, scope)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size), "Read audio list size")
    var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    if size > 0 {
        try result.withUnsafeMutableBytes { bytes in
            try check(
                AudioObjectGetPropertyData(id, &a, 0, nil, &size, bytes.baseAddress!),
                "Read audio list"
            )
        }
    }
    return result
}

func streamFormat(_ id: AudioObjectID) throws -> AudioStreamBasicDescription {
    try number(id, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
}

struct OutputDevice: Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String
}

struct AudioProcess {
    let id: AudioObjectID
    let bundle: String
    let running: Bool
    let path: String
}

struct AppChoice: Equatable {
    let label: String
    let bundleID: String
}

struct RouteConfig: Codable, Equatable {
    var id: String
    var label: String
    var bundleID: String
    var targetUID: String
}

private let kCommonApps: [AppChoice] = [
    AppChoice(label: "Google Chrome", bundleID: "com.google.Chrome"),
    AppChoice(label: "Safari", bundleID: "com.apple.Safari"),
    AppChoice(label: "Firefox", bundleID: "org.mozilla.firefox"),
    AppChoice(label: "Arc", bundleID: "company.thebrowser.Browser"),
    AppChoice(label: "Orion", bundleID: "com.kagi.kagimacOS"),
    AppChoice(label: "Spotify", bundleID: "com.spotify.client"),
    AppChoice(label: "Music", bundleID: "com.apple.Music"),
    AppChoice(label: "Zoom", bundleID: "us.zoom.xos"),
    AppChoice(label: "Slack", bundleID: "com.tinyspeck.slackmacgap"),
    AppChoice(label: "Discord", bundleID: "com.hnc.Discord"),
]

func outputDevices() throws -> [OutputDevice] {
    try objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        .compactMap { id in
            let streams = try objects(
                id,
                kAudioDevicePropertyStreams,
                scope: kAudioObjectPropertyScopeOutput
            )
            guard !streams.isEmpty else { return nil }
            let alive = try number(id, kAudioDevicePropertyDeviceIsAlive, UInt32(0))
            guard alive != 0 else { return nil }
            return try OutputDevice(
                id: id,
                uid: string(id, kAudioDevicePropertyDeviceUID),
                name: string(id, kAudioObjectPropertyName)
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

func audioProcesses() throws -> [AudioProcess] {
    try objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        .compactMap { id in
            guard let pid = try? number(id, kAudioProcessPropertyPID, Int32(0)),
                  let bundle = try? string(id, kAudioProcessPropertyBundleID),
                  !bundle.isEmpty else { return nil }
            var path = [CChar](repeating: 0, count: 4096)
            let count = routerProcessPath(pid, &path, UInt32(path.count))
            let running = (try? number(id, kAudioProcessPropertyIsRunningOutput, UInt32(0))) ?? 0
            let pathStr = count > 0
                ? String(
                    decoding: path.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
                    as: UTF8.self
                )
                : ""
            return AudioProcess(id: id, bundle: bundle, running: running != 0, path: pathStr)
        }
}

func displayNameForBundle(_ bundleID: String, path: String = "") -> String {
    if let known = kCommonApps.first(where: { $0.bundleID == bundleID }) {
        return known.label
    }
    if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
       let localized = app.localizedName, !localized.isEmpty {
        return localized
    }
    if let range = path.range(of: ".app/") {
        let appDir = String(path[..<range.lowerBound])
        let base = URL(fileURLWithPath: appDir).lastPathComponent
        if !base.isEmpty { return base }
    }
    return bundleID
}

func processMatchesBundle(_ process: AudioProcess, bundleID: String) -> Bool {
    if process.bundle == bundleID || process.bundle.hasPrefix(bundleID + ".") {
        return true
    }
    // Helper sub-processes (e.g. WebKit / browser renderers) live inside the parent .app bundle
    if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
        let prefix = appURL.path.hasSuffix("/") ? appURL.path : appURL.path + "/"
        if process.path.hasPrefix(prefix) {
            return true
        }
    }
    return false
}

@concurrent func connectAudio(
    device: AudioObjectID,
    inputStart: UInt32,
    meterAddress: UInt
) async throws -> UInt {
    var proc: AudioDeviceIOProcID?
    try check(
        routerCreateIOProc(device, inputStart, OpaquePointer(bitPattern: meterAddress), &proc),
        "Connect app audio"
    )
    guard let proc else {
        throw AudioFailure(message: "Core Audio did not return an audio callback.")
    }
    let result = AudioDeviceStart(device, proc)
    if result != noErr {
        AudioDeviceDestroyIOProcID(device, proc)
        try check(result, "Start app audio")
    }
    return unsafeBitCast(proc, to: UInt.self)
}

@MainActor final class RouteEngine {
    let name: String
    let output: OutputDevice
    let processIDs: [AudioObjectID]
    var tap: AudioObjectID = 0
    var aggregate: AudioObjectID = 0
    var ioProc: AudioDeviceIOProcID?
    let meter: OpaquePointer
    let logger = Logger(subsystem: kBundleIdentifier, category: "Audio")
    var sampleRate: Double = 0
    var started = false

    init(name: String, output: OutputDevice, processIDs: [AudioObjectID]) throws {
        self.name = name
        self.output = output
        self.processIDs = processIDs
        guard let m = meterCreate() else {
            throw AudioFailure(message: "Unable to allocate audio meter.")
        }
        self.meter = m
    }

    func start(bundleIDs: [String] = []) async throws {
        do {
            let description = CATapDescription(stereoMixdownOfProcesses: processIDs)
            description.name = "Audio Router - \(name)"
            description.muteBehavior = .mutedWhenTapped
            description.isPrivate = true
            description.isExclusive = false
            if #available(macOS 26.0, *), !bundleIDs.isEmpty {
                description.isProcessRestoreEnabled = true
                description.bundleIDs = bundleIDs
            }
            try check(AudioHardwareCreateProcessTap(description, &tap), "Create \(name) audio tap")
            let format = try number(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32 else {
                throw AudioFailure(
                    message: "The app audio format is unsupported. Expected 32-bit float PCM."
                )
            }
            let tapUID = try string(tap, kAudioTapPropertyUID)
            let dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Audio Router - \(name)",
                kAudioAggregateDeviceUIDKey: "\(kAggregatePrefix)\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceMainSubDeviceKey: output.uid,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output.uid]],
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationMaxQuality,
                ]],
            ]
            try check(
                AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregate),
                "Create \(name) output"
            )
            var alive = false
            for _ in 0..<40 {
                if try number(aggregate, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 0 {
                    alive = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard alive else {
                throw AudioFailure(message: "The selected audio device did not become ready.")
            }
            try Task.checkCancellation()
            let hardwareInputs = try objects(
                output.id,
                kAudioDevicePropertyStreams,
                scope: kAudioObjectPropertyScopeInput
            ).count
            let inputs = try objects(
                aggregate,
                kAudioDevicePropertyStreams,
                scope: kAudioObjectPropertyScopeInput
            )
            let outputs = try objects(
                aggregate,
                kAudioDevicePropertyStreams,
                scope: kAudioObjectPropertyScopeOutput
            )
            guard inputs.count > hardwareInputs, !outputs.isEmpty else {
                throw AudioFailure(message: "Audio tap input or device output is missing.")
            }
            var streamRates: [Double] = []
            for stream in Array(inputs.dropFirst(hardwareInputs)) + outputs {
                let f = try streamFormat(stream)
                streamRates.append(f.mSampleRate)
                guard f.mFormatID == kAudioFormatLinearPCM,
                      f.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                      f.mBitsPerChannel == 32 else {
                    throw AudioFailure(
                        message: "The selected output uses an unsupported audio format."
                    )
                }
            }
            sampleRate = try number(aggregate, kAudioDevicePropertyNominalSampleRate, Double(0))
            guard sampleRate > 0, streamRates.allSatisfy({ abs($0 - sampleRate) < 0.01 }) else {
                throw AudioFailure(
                    message: "Input and output sample rates do not match. Routing stopped to avoid distorted playback."
                )
            }
            let procAddress = try await connectAudio(
                device: aggregate,
                inputStart: UInt32(hardwareInputs),
                meterAddress: UInt(bitPattern: meter)
            )
            ioProc = unsafeBitCast(procAddress, to: AudioDeviceIOProcID.self)
            started = true
            try Task.checkCancellation()
            logger.notice(
                "Started \(self.name, privacy: .public) -> \(self.output.name, privacy: .public) at \(self.sampleRate) Hz"
            )
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let ioProc {
            if started {
                let s = AudioDeviceStop(aggregate, ioProc)
                if s != noErr { logger.error("Stop audio: \(s)") }
            }
            let s = AudioDeviceDestroyIOProcID(aggregate, ioProc)
            if s != noErr { logger.error("Destroy callback: \(s)") }
            self.ioProc = nil
        }
        started = false
        if aggregate != 0 {
            let s = AudioHardwareDestroyAggregateDevice(aggregate)
            if s != noErr { logger.error("Destroy aggregate: \(s)") }
            aggregate = 0
        }
        if tap != 0 {
            let s = AudioHardwareDestroyProcessTap(tap)
            if s != noErr { logger.error("Destroy tap: \(s)") }
            tap = 0
        }
    }

    func releaseMeter() { meterDestroy(meter) }
    var frames: UInt64 { meterFrames(meter) }
    var callbacks: UInt64 { meterCallbacks(meter) }
    var peak: Float { meterPeak(meter) }
}

@MainActor final class RouteRowUI {
    let routeID: String
    let appPopup = NSPopUpButton()
    let devicePopup = NSPopUpButton()
    let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    let statusLabel = NSTextField(wrappingLabelWithString: "Not started")
    let container = NSStackView()

    init(routeID: String, target: AnyObject, onAppChange: Selector, onDeviceChange: Selector, onRemove: Selector) {
        self.routeID = routeID
        appPopup.target = target
        appPopup.action = onAppChange
        appPopup.identifier = NSUserInterfaceItemIdentifier(routeID)
        appPopup.widthAnchor.constraint(equalToConstant: 190).isActive = true

        devicePopup.target = target
        devicePopup.action = onDeviceChange
        devicePopup.identifier = NSUserInterfaceItemIdentifier(routeID)
        devicePopup.widthAnchor.constraint(equalToConstant: 250).isActive = true

        removeButton.target = target
        removeButton.action = onRemove
        removeButton.identifier = NSUserInterfaceItemIdentifier(routeID)
        removeButton.bezelStyle = .rounded

        let row = NSStackView(views: [appPopup, devicePopup, removeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor

        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 4
        container.addArrangedSubview(row)
        container.addArrangedSubview(statusLabel)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var statusItem: NSStatusItem!
    let routesStack = NSStackView()
    let summary = NSTextField(
        wrappingLabelWithString: "Assign an output device for each app, then start routing."
    )
    let action = NSButton(title: "Start Routing", target: nil, action: nil)

    var routes: [RouteConfig] = []
    var rowUIs: [String: RouteRowUI] = [:]
    var devices: [OutputDevice] = []
    var appChoices: [AppChoice] = []
    var engines: [String: RouteEngine] = [:]

    var enabled = false
    var updating = false
    var task: Task<Void, Never>?
    var timer: Timer?
    let defaults = UserDefaults.standard
    var lastSignature = ""
    var connectionStartedAt: Date?
    let logger = Logger(subsystem: kBundleIdentifier, category: "App")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        loadRoutes()
        buildWindow()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(
            systemSymbolName: "speaker.wave.2",
            accessibilityDescription: "Audio Router"
        )
        statusItem.button?.target = self
        statusItem.button?.action = #selector(showWindow)
        rebuildRows()
        refreshMenus()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        if CommandLine.arguments.contains("--start") || defaults.bool(forKey: "routingEnabled") {
            startRouting()
        }
    }

    func loadRoutes() {
        if let data = defaults.data(forKey: "routes.v1"),
           let decoded = try? JSONDecoder().decode([RouteConfig].self, from: data),
           !decoded.isEmpty {
            routes = decoded
            return
        }
        routes = [
            RouteConfig(id: UUID().uuidString, label: "Google Chrome", bundleID: "com.google.Chrome", targetUID: ""),
            RouteConfig(id: UUID().uuidString, label: "Safari", bundleID: "com.apple.Safari", targetUID: ""),
        ]
    }

    func saveRoutes() {
        if let data = try? JSONEncoder().encode(routes) {
            defaults.set(data, forKey: "routes.v1")
        }
    }

    func buildWindow() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit Audio Router",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        menu.addItem(appItem)
        NSApp.mainMenu = menu

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 610, height: 380),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Audio Router"
        window.delegate = self
        window.center()
        window.isReleasedWhenClosed = false

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 16
        root.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)

        let title = NSTextField(labelWithString: "Per-app audio outputs")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        root.addArrangedSubview(title)

        routesStack.orientation = .vertical
        routesStack.alignment = .leading
        routesStack.spacing = 12
        root.addArrangedSubview(routesStack)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 10
        action.target = self
        action.action = #selector(toggleRouting)
        action.bezelStyle = .rounded
        let addBtn = NSButton(title: "+ Add Route", target: self, action: #selector(addRouteClicked))
        addBtn.bezelStyle = .rounded
        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(refreshClicked))
        refreshBtn.bezelStyle = .rounded
        buttons.addArrangedSubview(action)
        buttons.addArrangedSubview(addBtn)
        buttons.addArrangedSubview(refreshBtn)
        root.addArrangedSubview(buttons)

        summary.font = .systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor
        root.addArrangedSubview(summary)

        window.contentView = root
    }

    func rebuildRows() {
        for view in routesStack.arrangedSubviews {
            routesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowUIs.removeAll()
        for route in routes {
            let ui = RouteRowUI(
                routeID: route.id,
                target: self,
                onAppChange: #selector(appSelectionChanged(_:)),
                onDeviceChange: #selector(deviceSelectionChanged(_:)),
                onRemove: #selector(removeRouteClicked(_:))
            )
            ui.removeButton.isEnabled = routes.count > 1
            rowUIs[route.id] = ui
            routesStack.addArrangedSubview(ui.container)
        }
    }

    func collectAppChoices() -> [AppChoice] {
        var seen: [String: AppChoice] = [:]
        for item in kCommonApps {
            seen[item.bundleID] = item
        }
        if let procs = try? audioProcesses() {
            for proc in procs {
                if seen[proc.bundle] == nil {
                    seen[proc.bundle] = AppChoice(
                        label: displayNameForBundle(proc.bundle, path: proc.path),
                        bundleID: proc.bundle
                    )
                }
            }
        }
        for route in routes where seen[route.bundleID] == nil {
            seen[route.bundleID] = AppChoice(label: route.label, bundleID: route.bundleID)
        }
        return seen.values.sorted {
            $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    @objc func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    @objc func refreshClicked() { refreshMenus() }

    @objc func addRouteClicked() {
        let used = Set(routes.map(\.bundleID))
        let next = collectAppChoices().first(where: { !used.contains($0.bundleID) })
            ?? AppChoice(label: "Firefox", bundleID: "org.mozilla.firefox")
        routes.append(RouteConfig(id: UUID().uuidString, label: next.label, bundleID: next.bundleID, targetUID: ""))
        saveRoutes()
        rebuildRows()
        refreshMenus()
        if enabled { startRouting() }
    }

    @objc func removeRouteClicked(_ sender: NSButton) {
        guard routes.count > 1, let id = sender.identifier?.rawValue else { return }
        routes.removeAll { $0.id == id }
        saveRoutes()
        rebuildRows()
        refreshMenus()
        if enabled { startRouting() }
    }

    @objc func appSelectionChanged(_ sender: NSPopUpButton) {
        guard let id = sender.identifier?.rawValue,
              let bundleID = sender.selectedItem?.representedObject as? String,
              let idx = routes.firstIndex(where: { $0.id == id }) else { return }
        routes[idx].bundleID = bundleID
        routes[idx].label = sender.selectedItem?.title ?? bundleID
        saveRoutes()
        if enabled { startRouting() }
    }

    @objc func deviceSelectionChanged(_ sender: NSPopUpButton) {
        guard let id = sender.identifier?.rawValue,
              let uid = sender.selectedItem?.representedObject as? String,
              let idx = routes.firstIndex(where: { $0.id == id }) else { return }
        routes[idx].targetUID = uid
        saveRoutes()
        if enabled { startRouting() }
    }

    func refreshMenus() {
        do {
            devices = try outputDevices().filter { !$0.uid.hasPrefix(kAggregatePrefix) }
            appChoices = collectAppChoices()
            for route in routes {
                guard let ui = rowUIs[route.id] else { continue }
                ui.appPopup.removeAllItems()
                for app in appChoices {
                    ui.appPopup.addItem(withTitle: app.label)
                    ui.appPopup.lastItem?.representedObject = app.bundleID
                }
                if let match = ui.appPopup.itemArray.first(where: {
                    ($0.representedObject as? String) == route.bundleID
                }) {
                    ui.appPopup.select(match)
                }

                ui.devicePopup.removeAllItems()
                ui.devicePopup.addItem(withTitle: "System Default")
                ui.devicePopup.lastItem?.representedObject = ""
                for device in devices {
                    ui.devicePopup.addItem(withTitle: device.name)
                    ui.devicePopup.lastItem?.representedObject = device.uid
                }
                if let match = ui.devicePopup.itemArray.first(where: {
                    ($0.representedObject as? String) == route.targetUID
                }) {
                    ui.devicePopup.select(match)
                } else if !route.targetUID.isEmpty {
                    ui.devicePopup.addItem(withTitle: "Disconnected output")
                    ui.devicePopup.lastItem?.representedObject = route.targetUID
                    ui.devicePopup.select(ui.devicePopup.lastItem)
                }
            }
        } catch {
            showError(error)
        }
    }

    @objc func toggleRouting() {
        if enabled { stopRouting() } else { startRouting() }
    }

    func startRouting() {
        guard !updating else { return }
        enabled = true
        defaults.set(true, forKey: "routingEnabled")
        action.title = "Stop Routing"
        saveRoutes()
        lastSignature = ""
        reconcile()
    }

    func stopEngines() {
        for engine in engines.values {
            engine.stop()
            engine.releaseMeter()
        }
        engines.removeAll()
    }

    func stopRouting() {
        task?.cancel()
        enabled = false
        defaults.set(false, forKey: "routingEnabled")
        action.title = "Start Routing"
        if !updating { stopEngines() }
        for ui in rowUIs.values { ui.statusLabel.stringValue = "Routing stopped" }
        summary.stringValue = updating
            ? "Stopping after macOS releases the pending device connection."
            : "Apps use their normal system audio output."
        writeStatus()
    }

    func reconcile() {
        guard enabled, !updating else { return }
        updating = true
        connectionStartedAt = Date()
        action.isEnabled = true
        for ui in rowUIs.values { ui.statusLabel.stringValue = "Connecting to selected output..." }
        summary.stringValue = "Connecting audio. If this stays pending, reconnect the output device."
        writeStatus()
        let activeRoutes = routes
        task = Task { @MainActor in
            defer {
                updating = false
                connectionStartedAt = nil
                action.isEnabled = true
                if !enabled { stopEngines() }
            }
            do {
                summary.textColor = .secondaryLabelColor
                let available = try outputDevices()
                let processes = try audioProcesses()
                let defaultID = try number(
                    AudioObjectID(kAudioObjectSystemObject),
                    kAudioHardwarePropertyDefaultOutputDevice,
                    AudioObjectID(0)
                )
                stopEngines()
                for route in activeRoutes {
                    try Task.checkCancellation()
                    guard let ui = rowUIs[route.id] else { continue }
                    guard let device = available.first(where: {
                        $0.uid == route.targetUID || (route.targetUID.isEmpty && $0.id == defaultID)
                    }) else {
                        ui.statusLabel.stringValue = "Output disconnected. Using system default until it returns."
                        continue
                    }
                    if device.id == defaultID {
                        ui.statusLabel.stringValue = "Using \(device.name) through system default."
                        continue
                    }
                    let matched = processes.filter { processMatchesBundle($0, bundleID: route.bundleID) }
                    if matched.isEmpty {
                        ui.statusLabel.stringValue = "Waiting for \(route.label) to start audio."
                        continue
                    }
                    let engine = try RouteEngine(
                        name: route.label,
                        output: device,
                        processIDs: matched.map(\.id).sorted()
                    )
                    let restoreBundles = Array(Set([route.bundleID] + matched.map(\.bundle)))
                    do {
                        try await engine.start(bundleIDs: restoreBundles)
                    } catch {
                        engine.releaseMeter()
                        throw error
                    }
                    engines[route.id] = engine
                    ui.statusLabel.stringValue = "Connected to \(device.name). Waiting for audio."
                }
                summary.stringValue = "Routing is on. Closing this window keeps it running in the menu bar."
                lastSignature = try signature()
                writeStatus()
            } catch is CancellationError {
                stopEngines()
            } catch {
                stopEngines()
                enabled = false
                defaults.set(false, forKey: "routingEnabled")
                action.title = "Start Routing"
                showError(error)
                writeStatus()
            }
        }
    }

    func signature() throws -> String {
        let defaultID = try number(
            AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyDefaultOutputDevice,
            AudioObjectID(0)
        )
        let bundleSet = Set(routes.map(\.bundleID))
        let p = try audioProcesses()
            .filter { proc in bundleSet.contains { processMatchesBundle(proc, bundleID: $0) } }
            .map { "\($0.id):\($0.bundle)" }
            .sorted()
        let d = try outputDevices()
            .filter { !$0.uid.hasPrefix(kAggregatePrefix) }
            .map { "\($0.id):\($0.uid)" }
            .sorted()
        return "\(defaultID)|" + p.joined(separator: ",") + "|" + d.joined(separator: ",")
    }

    func tick() {
        guard enabled else { return }
        if updating {
            if let connectionStartedAt, Date().timeIntervalSince(connectionStartedAt) > 8 {
                summary.stringValue = "macOS is waiting on audio access. Check System Settings > Privacy & Security > Screen & System Audio Recording, then reopen Audio Router."
                summary.textColor = .systemOrange
                writeStatus()
            }
            return
        }
        do {
            let current = try signature()
            if current != lastSignature {
                refreshMenus()
                reconcile()
                return
            }
            for (routeID, engine) in engines {
                guard let ui = rowUIs[routeID] else { continue }
                let label = engine.peak > 0.000001 ? "Receiving audio" : "Waiting for audio"
                ui.statusLabel.stringValue = "\(label) | \(engine.output.name) | \(Int(engine.sampleRate)) Hz | \(engine.frames) frames"
            }
            writeStatus()
        } catch {
            showError(error)
        }
    }

    func showError(_ error: Error) {
        summary.stringValue = error.localizedDescription
        summary.textColor = .systemRed
        logger.error("\(error.localizedDescription, privacy: .public)")
    }

    func writeStatus() {
        let rows = routes.map { route -> [String: Any] in
            let e = engines[route.id]
            return [
                "app": route.label,
                "bundleID": route.bundleID,
                "targetUID": route.targetUID,
                "status": rowUIs[route.id]?.statusLabel.stringValue ?? "",
                "frames": e?.frames ?? 0,
                "callbacks": e?.callbacks ?? 0,
                "peak": e?.peak ?? 0,
                "invalidBuffers": e.map { meterInvalidBuffers($0.meter) } ?? 0,
            ]
        }
        do {
            let dir = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AudioRouter")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload: [String: Any] = [
                "enabled": enabled,
                "connecting": updating,
                "message": summary.stringValue,
                "updatedAt": ISO8601DateFormatter().string(from: Date()),
                "routes": rows,
            ]
            let data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys]
            )
            try data.write(to: dir.appendingPathComponent("status.json"), options: .atomic)
        } catch {
            logger.error("Cannot save status: \(error.localizedDescription, privacy: .public)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        task?.cancel()
        stopEngines()
    }
}

if CommandLine.arguments.contains("--list") {
    do {
        for x in try outputDevices() {
            print("DEVICE \(x.id) \(x.name) \(x.uid)")
        }
        for p in try audioProcesses() {
            print("PROCESS \(p.id) \(p.bundle) playing=\(p.running)")
        }
    } catch {
        fputs("\(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
