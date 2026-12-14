import AppKit
import Combine
import SwiftUI

@MainActor
final class ProjectTagController: NSObject {
    private enum Side { case left, right }

    private struct PairKey: Hashable {
        let leftWindowID: CGWindowID
        let rightWindowID: CGWindowID
    }

    private final class Session {
        var launch: ProjectTagLaunch
        var leftPanel: ProjectTagPanel?
        var rightPanel: ProjectTagPanel?
        var invalidSamples = 0
        var awaitingReturn = false
        var leftHovered = false
        var rightHovered = false

        init(launch: ProjectTagLaunch) {
            self.launch = launch
        }
    }

    private let settings: PanelSettings
    private var sessions: [PairKey: Session] = [:]
    private var settingsObserver: AnyCancellable?
    private var timer: Timer?
    private let discovery = ProjectTagWindowDiscovery()
    private var scan: Task<Void, Never>?
    private var lifecycleTicks = 0
    private var paused = false

    init(settings: PanelSettings) {
        self.settings = settings
        super.init()
        settingsObserver = Publishers.CombineLatest3(settings.$projectTagsEnabled,
                                                      settings.$projectTagHoverEnabled,
                                                      settings.$hiddenProjectTagNames)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.updateMonitoring()
                self?.refreshVisibility()
                self?.updateHover()
            }
    }

    func setPaused(_ paused: Bool) {
        self.paused = paused
        updateMonitoring()
    }

    func suspendPanels(on displayID: CGDirectDisplayID) {
        for session in sessions.values where session.launch.displayID == displayID {
            let panels = [session.leftPanel, session.rightPanel].compactMap { $0 }
            guard panels.contains(where: { $0.isVisible && $0.isOnActiveSpace }) else { continue }
            session.awaitingReturn = true
            for panel in panels { panel.orderOut(nil) }
        }
    }

    private func updateMonitoring() {
        guard settings.projectTagsEnabled, !paused else {
            timer?.invalidate()
            timer = nil
            scan?.cancel()
            scan = nil
            return
        }
        guard timer == nil else { return }
        lifecycleTicks = 0
        timer = Timer.scheduledTimer(timeInterval: 0.15, target: self,
                                     selector: #selector(tick), userInfo: nil, repeats: true)
        scheduleScan(discover: true)
    }

    func show(_ launch: ProjectTagLaunch) {
        upsert(launch, preferNewNames: false)
    }

    private func upsert(_ launch: ProjectTagLaunch, preferNewNames: Bool) {
        guard let screen = screen(displayID: launch.displayID) else { return }
        let key = PairKey(leftWindowID: launch.leftWindowID, rightWindowID: launch.rightWindowID)
        if let session = sessions[key] {
            let merged = session.launch.merging(launch, preferUpdateNames: preferNewNames)
            session.invalidSamples = 0
            guard merged != session.launch else {
                updateVisibility(session)
                return
            }
            closePanels(session)
            session.launch = merged
            createPanels(session, screen: screen)
            updateVisibility(session)
            return
        }
        let session = Session(launch: launch)
        createPanels(session, screen: screen)
        sessions[key] = session
        updateVisibility(session)
    }

    func stop() {
        settingsObserver?.cancel()
        setPaused(true)
        for session in sessions.values { close(session) }
        sessions.removeAll()
    }

    @objc private func tick() {
        updateHover()
        lifecycleTicks += 1
        if lifecycleTicks >= 10 {
            if scan == nil {
                lifecycleTicks = 0
                scheduleScan(discover: true)
            }
        } else if lifecycleTicks.isMultiple(of: 4) {
            scheduleScan(discover: false)
        }
    }

    private func scheduleScan(discover: Bool) {
        guard scan == nil, discover || !sessions.isEmpty else { return }
        let launches = sessions.values.map(\.launch)
        scan = Task(priority: .utility) { [weak self, discovery] in
            let pairs = discover ? await discovery.currentPairs() : []
            let validation = await discovery.validate(launches)
            guard let self, !Task.isCancelled else { return }
            self.scan = nil
            guard self.settings.projectTagsEnabled else { return }
            for launch in launches {
                let key = PairKey(leftWindowID: launch.leftWindowID, rightWindowID: launch.rightWindowID)
                guard let session = self.sessions[key], session.launch == launch else { continue }
                session.invalidSamples = validation.invalid.contains(launch) ? session.invalidSamples + 1 : 0
                if session.awaitingReturn, validation.visible.contains(launch) {
                    session.awaitingReturn = false
                    self.updateVisibility(session)
                }
                if session.invalidSamples >= 3 {
                    self.close(session)
                    self.sessions[key] = nil
                }
            }
            for pair in pairs { self.upsert(pair, preferNewNames: true) }
        }
    }

    private func createPanels(_ session: Session, screen: NSScreen) {
        if let projectName = session.launch.leftProjectName {
            session.leftPanel = makePanel(projectName: projectName, screen: screen, side: .left)
        }
        if let projectName = session.launch.rightProjectName {
            session.rightPanel = makePanel(projectName: projectName, screen: screen, side: .right)
        }
    }

    private func makePanel(projectName: String, screen: NSScreen, side: Side) -> ProjectTagPanel {
        let host = NSHostingView(rootView: ProjectTagView(projectName: projectName))
        let fitting = host.fittingSize
        let size = NSSize(width: min(max(fitting.width, 72), 280), height: 30)
        host.frame = NSRect(origin: .zero, size: size)
        let panel = ProjectTagPanel(contentView: host)
        panel.setFrame(panelFrame(size: size, screen: screen, side: side), display: false)
        panel.alphaValue = 0.25
        return panel
    }

    private func panelFrame(size: NSSize, screen: NSScreen, side: Side) -> NSRect {
        let horizontalMargin: CGFloat = 18
        let topMargin: CGFloat = 16
        let x = side == .left ? screen.frame.minX + horizontalMargin : screen.frame.maxX - horizontalMargin - size.width
        return NSRect(x: x, y: screen.frame.maxY - topMargin - size.height,
                      width: size.width, height: size.height)
    }

    private func refreshVisibility() {
        for session in sessions.values { updateVisibility(session) }
    }

    private func updateVisibility(_ session: Session) {
        guard !session.awaitingReturn else { return }
        updateVisibility(session.leftPanel, projectName: session.launch.leftProjectName)
        updateVisibility(session.rightPanel, projectName: session.launch.rightProjectName)
    }

    private func updateVisibility(_ panel: ProjectTagPanel?, projectName: String?) {
        guard let panel, let projectName else { return }
        if settings.projectTagsEnabled && !settings.hidesProjectTag(named: projectName) {
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }

    private func updateHover() {
        let pointer = NSEvent.mouseLocation
        for session in sessions.values {
            if let panel = session.leftPanel {
                setHovered(settings.projectTagHoverEnabled && panel.frame.contains(pointer),
                           panel: panel, current: &session.leftHovered)
            }
            if let panel = session.rightPanel {
                setHovered(settings.projectTagHoverEnabled && panel.frame.contains(pointer),
                           panel: panel, current: &session.rightHovered)
            }
        }
    }

    private func setHovered(_ hovered: Bool, panel: ProjectTagPanel, current: inout Bool) {
        guard current != hovered else { return }
        current = hovered
        panel.animator().alphaValue = hovered ? 0.9 : 0.25
    }

    private func screen(displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }

    private func close(_ session: Session) {
        closePanels(session)
    }

    private func closePanels(_ session: Session) {
        for panel in [session.leftPanel, session.rightPanel].compactMap({ $0 }) {
            panel.orderOut(nil)
            panel.close()
        }
        session.leftPanel = nil
        session.rightPanel = nil
    }
}
