import AppKit
import BelloCore
import DesignSystem
import Engine

/// Follow-ups waiting for the running turn, listed above the composer with their delivery state ("Sending…" until the
/// server acknowledges, then "Queued" or "Steering"), and Steer Now / Remove for each (AGENTS.md UX rule 5). Steer Now
/// shows "Requesting steer…" until the server acknowledges the change; only then "Steering" (A18). Zero height when
/// the queue is empty. Rows are identified by the queued prompt's server ID.
@MainActor
final class QueuedPromptsView: NSView {
    private let thread: ThreadModel
    private let stack = NSStackView()
    private var collapsed: NSLayoutConstraint!
    private var loop: ObservationLoop?
    private var shown: [QueuedPrompt] = []
    private var shownRunning = false
    /// Steer requests sent and not yet answered by the server (the engine shows the new delivery optimistically).
    private(set) var requestingSteer: Set<MessageID> = []
    private var shownRequesting: Set<MessageID> = []
    private var tasks: [MessageID: Task<Void, Never>] = [:]

    init(thread: ThreadModel) {
        self.thread = thread
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        collapsed = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Space.s14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Space.s6),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: DS.Space.s2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Space.s2).withPriority(.defaultHigh),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Queued follow-ups")
        loop = ObservationLoop { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        loop?.cancel()
        for task in tasks.values { task.cancel() }
    }

    var rowCount: Int { shown.count }
    /// The state labels shown, top to bottom (tests).
    var rowStates: [String] {
        shown.map { Self.stateLabel($0, running: shownRunning, requestingSteer: shownRequesting.contains($0.id)) }
    }

    /// The oldest queued follow-up Steer Now can move (Thread ▸ Steer Oldest Queued Message Now).
    var steerableID: MessageID? {
        thread.queue.first { $0.state == .queued && $0.delivery != .steer && !requestingSteer.contains($0.id) }?.id
    }

    /// The newest queued follow-up (Thread ▸ Remove Latest Queued Message).
    var removableID: MessageID? { thread.queue.last { $0.state == .queued && !requestingSteer.contains($0.id) }?.id }

    func steerOldest() {
        guard let id = steerableID else { return NSSound.beep() }
        steer(id)
    }

    func removeLatest() {
        guard let id = removableID else { return NSSound.beep() }
        remove(id)
    }

    /// The row's state label (UX rule 5: never claim a delivery the server has not acknowledged).
    static func stateLabel(_ prompt: QueuedPrompt, running: Bool, requestingSteer: Bool) -> String {
        if requestingSteer { return "Requesting steer…" }
        // After Stop, opencode keeps queued prompts parked until the next message (it does not send them alone).
        return switch (prompt.state, prompt.delivery, running) {
        case (.sending, _, _): "Sending…"
        case (.queued, _, false): "Parked"
        case (.queued, .steer, true): "Steering"
        case (.queued, _, true): "Queued"
        }
    }

    private func render() {
        let queue = thread.queue
        let running = thread.isRunning
        guard queue != shown || running != shownRunning || requestingSteer != shownRequesting else { return }
        shown = queue
        shownRunning = running
        shownRequesting = requestingSteer
        for view in stack.arrangedSubviews { view.removeFromSuperview() }
        isHidden = queue.isEmpty
        collapsed.isActive = queue.isEmpty
        for prompt in queue {
            let row = row(for: prompt)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private func row(for prompt: QueuedPrompt) -> NSView {
        let requesting = requestingSteer.contains(prompt.id)
        let state = Self.stateLabel(prompt, running: shownRunning, requestingSteer: requesting)
        let icon = ProjectIcon()
        icon.symbolName = prompt.delivery == .steer ? "arrow.turn.down.right" : "text.badge.plus"
        icon.tint = DS.Color.icon
        let label = NSTextField(labelWithString: state)
        label.font = DS.TextRole.labelEmph.font
        label.textColor = DS.Color.text2
        let text = NSTextField(labelWithString: prompt.text.replacingOccurrences(of: "\n", with: " "))
        text.font = DS.TextRole.label.font
        text.textColor = DS.Color.text
        text.lineBreakMode = .byTruncatingTail
        text.setContentCompressionResistancePriority(.defaultLow - 10, for: .horizontal)
        let steer = Self.button("Steer Now", symbol: "arrow.turn.down.right", target: self, action: #selector(steerClicked(_:)))
        let remove = Self.button("Remove", symbol: "xmark", target: self, action: #selector(removeClicked(_:)))
        for button in [steer, remove] {
            button.identifier = NSUserInterfaceItemIdentifier(prompt.id.rawValue)
            button.isEnabled = prompt.state == .queued && !requesting
        }
        steer.isHidden = prompt.delivery == .steer
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [icon, label, text, spacer, steer, remove])
        row.spacing = DS.Space.s8
        row.alignment = .centerY
        row.heightAnchor.constraint(equalToConstant: DS.Size.control).isActive = true
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.row)
        row.setAccessibilityLabel("\(state): \(prompt.text)")
        if state == "Parked" {
            // A parked steer message has no Steer Now (it already is one): say only what happens to it (NEON-12).
            row.toolTip = prompt.delivery == .steer
                ? "The turn was stopped. This message waits and goes with your next one."
                : "The turn was stopped. This message waits and goes with your next one; Steer Now sends it now."
        }
        return row
    }

    private static func button(_ title: String, symbol: String, target: AnyObject, action: Selector) -> DSButton {
        let button = DSButton(title: title, variant: .ghost, size: .small, symbolName: symbol, target: target, action: action)
        button.isMuted = true
        button.toolTip = title
        return button
    }

    @objc private func steerClicked(_ sender: NSView) {
        guard let raw = sender.identifier?.rawValue else { return }
        steer(MessageID(raw))
    }

    @objc private func removeClicked(_ sender: NSView) {
        guard let raw = sender.identifier?.rawValue else { return }
        remove(MessageID(raw))
    }

    /// Asks the server to steer `id`; the row says "Requesting steer…" until it answers (A18).
    func steer(_ id: MessageID) {
        guard !requestingSteer.contains(id) else { return }
        requestingSteer.insert(id)
        render()
        tasks[id] = Task { [weak self, thread] in
            await thread.steer(id)
            guard let self else { return }
            self.tasks[id] = nil
            self.requestingSteer.remove(id)
            self.render()
        }
    }

    private func remove(_ id: MessageID) {
        Task { [thread] in await thread.cancelQueued(id) }
    }
}
