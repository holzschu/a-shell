//
//  SceneDelegate.swift
//  a-Shell
//
//  Created by Nicolas Holzschuch on 30/06/2019.
//  Copyright © 2019 AsheKube. All rights reserved.
//

import UIKit
import CoreText
import SwiftUI
import WebKit // for WebAssembly
import SwiftTerm // for the terminal window
import ios_system
import MobileCoreServices
import Combine
import AVKit // for media playback
import AVFoundation // for media playback
import GameController
import TipKit // for helpful tips

private let appGroupID = (Bundle.main.infoDictionary?["AppGroupIdentifier"] as? String) ?? "group.AsheKube.a-Shell"

var inputFileURLBackup: URL?

let factoryFontSize = Float(13)
let factoryFontName = "Menlo"
let factoryCursorShape = "bar" // to solve issues with SwiftUI hiding the bottom pixels.
let factoryFontLigature = "contextual" // normal has a bug, so contextual by default
var directoriesUsed: [String:Int] = [:]

// Experimental: execute JS & webAssembly commands in reverse order, so they can be piped.
struct javascriptCommand {
    var thread_stdin_copy: UnsafeMutablePointer<FILE>? = nil
    var thread_stdout_copy: UnsafeMutablePointer<FILE>? = nil
    var thread_stderr_copy: UnsafeMutablePointer<FILE>? = nil
    var jsCommand: String = ""
    var webAssemblyGroup: DispatchGroup? = nil
    var originalCommand: String = ""
    var workingDirectory: String? = nil
    var stdout_fileName: String = ""
    var stderr_fileName: String = ""
}

// Tips:
@available(iOS 17, *)
let myToolbarTip = toolbarTip()
var internalBrowserStarted = false

extension UIBarButtonItem {
    var toolbarView: UIView? { customView ?? value(forKey: "view") as? UIView }

    var toolbarSelected: Bool {
        get {
            return isSelected
        }
        set {
            isSelected = newValue
        }
    }
}

private final class PhonePasteTarget: UIResponder {
    var receive: ((String) -> Void)?

    override init() {
        super.init()
        pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
        provider.loadObject(ofClass: NSString.self) { [weak self] value, _ in
            guard let text = value as? String else { return }
            DispatchQueue.main.async { self?.receive?(text) }
        }
    }
}

private final class PhoneSymbolItem: UIBarButtonItem {
    // The #+= group's entries in order: the text on each panel cell and the item whose action runs when it is chosen.
    var entries: [(value: String, item: UIBarButtonItem)] = []
    var symbols: [String] { entries.map(\.value) }
}

private final class PhoneSymbolButton: UIButton {
    var activateSymbol: (() -> Void)?
    override func accessibilityActivate() -> Bool {
        activateSymbol?()
        return true
    }
}

// The arrow key measures motion from touch-down, independently of the key's centre.
private func toolbarMotion(_ delta: CGPoint) -> (direction: String, arrowReady: Bool) {
    let horizontal = abs(delta.x) > abs(delta.y)
    let major = horizontal ? abs(delta.x) : abs(delta.y)
    let minor = horizontal ? abs(delta.y) : abs(delta.x)
    let direction = horizontal ? (delta.x > 0 ? "right" : "left") : (delta.y > 0 ? "down" : "up")
    return (direction, (major >= 12 && minor <= 0.58 * major) || hypot(delta.x, delta.y) >= 24)
}

// The combined arrow keys and the directions each one moves in; a flick on the key moves only along these.
private let combinedArrowDirections = ["up.down.left.right": ["up", "down", "left", "right"], "up.down": ["up", "down"], "left.right": ["left", "right"], "up": ["up"], "down": ["down"], "left": ["left"], "right": ["right"]]

// Holds the arrow key's own icon, so the key shows it again after a flick has shown a direction glyph, whether a
// tap moves the cursor (it does for a key from .toolbarDefinition, the stock key shows a hint instead), and the
// directions the key moves in.
private final class PrecisionArrowGesture: UILongPressGestureRecognizer {
    var restingImage: UIImage?
    var tapMoves = false
    var directions: [String] = []
}

// Keep the customizable item model and the iPad assistant, but avoid UIToolbar's
// automatic overflow on a phone keyboard's narrower key pitch.
final class PhoneKeyboardToolbar: UIInputView, UIGestureRecognizerDelegate {
    static let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold, scale: .medium)
    private var nativeToolbar: UIToolbar?
    // The glass capsule exists only on iOS 26 iPhones; every other device keeps the native toolbar.
    static var isCustom: Bool {
        if #available(iOS 26, *) { return UIDevice.current.userInterfaceIdiom == .phone }
        return false
    }
    private let glass = UIVisualEffectView()
    private let more = UIButton(type: .system)
    private let keyFeedback = UIImpactFeedbackGenerator(style: .light)
    private var keys: [UIBarButtonItem] = []
    var insertSymbol: ((String, UIBarButtonItem?) -> Void)?
    weak var outsideWindow: UIWindow?
    var pasteTarget: UIPasteConfigurationSupporting?
    var configureArrow: ((UIBarButtonItem, UIView) -> Void)?
    override var backgroundColor: UIColor? {
        didSet { nativeToolbar?.backgroundColor = backgroundColor }
    }
    // Forward the assigned color: reading tintColor back from this UIInputView returns white, even after .label was set (iOS 17.5), which drew the native toolbar's keys white on the terminal background.
    override var tintColor: UIColor! {
        willSet { nativeToolbar?.tintColor = newValue }
    }
    private var pasteControlStyle = UIUserInterfaceStyle.unspecified
    private var pasteControl: UIView?
    private var symbolItem: PhoneSymbolItem?
    private var symbolPanel: UIView?
    private var symbolCells: [UIButton] = []
    private var symbolFaces: [UIView] = []
    private var symbolStart = CGPoint.zero
    private var symbolWasPinned = false
    private var symbolArmed = false
    private var symbolSelection: Int?
    var symbolFontName = factoryFontName {
        didSet { symbolCells.forEach { $0.setNeedsUpdateConfiguration() } }
    }
    private var outsideTaps: [UITapGestureRecognizer] = []
    private var keyboardObservers: [NSObjectProtocol] = []
    private(set) var toolbarVisible = true
    private var keyboardAnimationDuration: TimeInterval = 0.25
    private var keyboardAnimationOptions: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]
    private var voiceOverObserver: NSObjectProtocol?
    private(set) var symbolsPinned = false
    static let symbolNames = ["%": "Percent", "[": "Left bracket", "]": "Right bracket", "{": "Left brace", "}": "Right brace", "+": "Plus", "#": "Hash", "_": "Underscore", "$": "Dollar", "-": "Hyphen", "/": "Slash", "~": "Tilde", "|": "Pipe", ".": "Period", "*": "Asterisk", ";": "Semicolon", "<": "Less-than", "&": "Ampersand", "=": "Equals", "\"": "Double quote", "'": "Single quote", "`": "Backtick", "\\": "Backslash", ">": "Greater-than"]
    var items: [UIBarButtonItem]? {
        get { nativeToolbar?.items ?? keys }
        set {
            if let nativeToolbar { nativeToolbar.items = newValue; return }
            keys.forEach { $0.customView?.removeFromSuperview() }
            keys = newValue ?? []
            let wasPinned = symbolsPinned, oldSymbols = symbolItem?.symbols
            symbolItem = nil
            for item in keys {
                if item.customView == nil {
                    let key = item is PhoneSymbolItem ? PhoneSymbolButton(type: .system) : UIButton(type: .system)
                    if let primary = item.primaryAction { key.addAction(primary, for: .touchUpInside) }
                    else {
                        key.addAction(UIAction { [weak item] _ in
                            guard let item, let action = item.action else { return }
                            UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
                        }, for: .touchUpInside)
                    }
                    key.configurationUpdateHandler = { button in
                        button.alpha = button.isHighlighted ? 0.5 : 1
                    }
                    item.customView = key
                }
                if #available(iOS 16, *), item.possibleTitles?.contains("paste") == true, let pasteTarget {
                    item.customView = makePasteControl(target: pasteTarget)
                }
                // Keep key colors outside the glass effect's legibility adaptation.
                if let key = item.customView { addSubview(key) }
                let combinedArrow = item.possibleTitles?.contains(where: { combinedArrowDirections[$0] != nil }) == true
                if combinedArrow, let key = item.customView { configureArrow?(item, key) }
                if let group = item as? PhoneSymbolItem, let key = item.customView as? UIButton {
                    symbolItem = group
                    group.toolbarSelected = symbolsPinned
                    key.removeTarget(nil, action: nil, for: .allEvents)
                    key.removeAction(identifiedBy: UIAction.Identifier("symbol-activation"), for: .primaryActionTriggered)
                    // Remove the synthesized touchUpInside UIAction as well as old recognizers.
                    key.enumerateEventHandlers { action, _, event, _ in
                        if let action { key.removeAction(action, for: event) }
                    }
                    key.gestureRecognizers?.forEach { key.removeGestureRecognizer($0) }
                    let touch = UILongPressGestureRecognizer(target: self, action: #selector(symbolTouch(_:)))
                    touch.minimumPressDuration = 0
                    key.addGestureRecognizer(touch)
                    key.isExclusiveTouch = true
                    key.accessibilityLabel = "Symbols"
                    key.accessibilityHint = "Tap for symbols. Swipe down for a period."
                    (key as? PhoneSymbolButton)?.activateSymbol = { [weak self] in self?.toggleSymbols() }
                    let periodEntry = group.entries.first { $0.value == "." }?.item
                    let period = UIAccessibilityCustomAction(name: Self.symbolNames["."] ?? ".") { [weak self] _ in
                        self?.chooseSymbol(".", entry: periodEntry); return true
                    }
                    key.accessibilityCustomActions = [period] + group.entries.filter { $0.value != "." }.map { entry in
                        UIAccessibilityCustomAction(name: Self.symbolNames[entry.value] ?? entry.value) { [weak self] _ in
                            self?.chooseSymbol(entry.value, entry: entry.item); return true
                        }
                    }
                    key.addAction(UIAction(identifier: UIAction.Identifier("symbol-activation")) { [weak self] _ in self?.toggleSymbols() }, for: .primaryActionTriggered)
                }
                // While VoiceOver runs, the two-direction keys get no flick and keep their touch-down haptic.
                let flickKey = item.possibleTitles?.contains("up.down.left.right") == true || (combinedArrow && !UIAccessibility.isVoiceOverRunning)
                if !flickKey, let key = item.customView as? UIButton {
                    key.removeTarget(self, action: #selector(keyTouchDown), for: .touchDown)
                    key.addTarget(self, action: #selector(keyTouchDown), for: .touchDown)
                }
            }
            if symbolItem == nil { closeSymbols() }
            else if wasPinned, symbolItem?.symbols != oldSymbols { closeSymbols(duration: 0); pinSymbols() }
            setNeedsLayout()
        }
    }

    init(frame: CGRect) {
        super.init(frame: frame, inputViewStyle: .default)
        guard #available(iOS 26, *), Self.isCustom else {
            let toolbar = UIToolbar(frame: bounds)
            nativeToolbar = toolbar
            addSubview(toolbar)
            return
        }
        backgroundColor = .clear
        allowsSelfSizing = true
        autoresizingMask = .flexibleHeight
        semanticContentAttribute = .forceLeftToRight
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = .systemGray5
        glass.effect = effect
        glass.layer.cornerRadius = 22
        glass.clipsToBounds = false
        glass.isUserInteractionEnabled = false
        glass.cornerConfiguration = .capsule()
        addSubview(glass)
        more.setImage(UIImage(systemName: "ellipsis", withConfiguration: Self.symbolConfiguration), for: .normal)
        more.accessibilityLabel = "More keys"
        more.showsMenuAsPrimaryAction = true
        more.addTarget(self, action: #selector(keyTouchDown), for: .touchDown)
        addSubview(more)
        if #available(iOS 17, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (toolbar: PhoneKeyboardToolbar, _: UITraitCollection) in
                toolbar.rebuildPasteControls()
            }
        }
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification] {
            keyboardObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                self.keyboardAnimationDuration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
                let curve = note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 0
                self.keyboardAnimationOptions = [.beginFromCurrentState, .allowUserInteraction, UIView.AnimationOptions(rawValue: curve << 16)]
                guard note.name == UIResponder.keyboardWillHideNotification else { return }
                // Rotation can hide the keyboard without ending the terminal's editing session.
                if (self.outsideWindow?.windowScene?.delegate as? SceneDelegate)?.terminalView?.isFirstResponder == true { return }
                self.closeSymbols(duration: self.keyboardAnimationDuration, options: self.keyboardAnimationOptions)
            })
        }
        voiceOverObserver = NotificationCenter.default.addObserver(forName: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.closeSymbols()
            guard let scene = self?.outsideWindow?.windowScene?.delegate as? SceneDelegate, scene.showToolbar else { return }
            scene.showEditorToolbar()
        }
    }

    deinit {
        keyboardObservers.forEach { NotificationCenter.default.removeObserver($0) }
        if let voiceOverObserver { NotificationCenter.default.removeObserver(voiceOverObserver) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @available(iOS 16, *)
    private func makePasteControl(target: UIPasteConfigurationSupporting) -> UIPasteControl {
        // The toolbar regenerates its keys whenever a service item registers, and a new control starts dimmed until the system validates it: reuse the current one while its colors still match.
        if let pasteControl = pasteControl as? UIPasteControl, pasteControl.target === target, pasteControlStyle == traitCollection.userInterfaceStyle {
            return pasteControl
        }
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
            ? UIColor(red: 44.0 / 255.0, green: 44.0 / 255.0, blue: 46.0 / 255.0, alpha: 1)
            : UIColor(red: 230.0 / 255.0, green: 230.0 / 255.0, blue: 235.0 / 255.0, alpha: 1)
        }.resolvedColor(with: traitCollection)
        configuration.baseForegroundColor = UIColor.label.resolvedColor(with: traitCollection)
        pasteControlStyle = traitCollection.userInterfaceStyle
        let paste = UIPasteControl(configuration: configuration)
        pasteControl = paste
        paste.target = target
        paste.addTarget(self, action: #selector(keyTouchDown), for: .touchDown)
        return paste
    }

    @available(iOS 16, *)
    private func rebuildPasteControls() {
        guard let pasteTarget else { return }
        // A new control starts dimmed until the system validates it: keep the current one while its resolved colors still match the style.
        guard pasteControlStyle != traitCollection.userInterfaceStyle else { return }
        for item in keys where item.possibleTitles?.contains("paste") == true {
            let frame = item.customView?.frame ?? .zero
            item.customView?.removeFromSuperview()
            let paste = makePasteControl(target: pasteTarget)
            paste.frame = frame
            item.customView = paste
            addSubview(paste)
        }
        setNeedsLayout()
    }
    // registerForTraitChanges covers iOS 17 and later.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #available(iOS 17, *) { return }
        if #available(iOS 16, *), traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { rebuildPasteControls() }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        keyFeedback.prepare()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            if #available(iOS 16, *) { self.rebuildPasteControls() }
        }
    }

    @objc private func keyTouchDown() { keyFeedback.impactOccurred() }

    func animateKeyboardChange(_ changes: @escaping () -> Void) {
        if let coordinator = outsideWindow?.rootViewController?.transitionCoordinator {
            coordinator.animate(alongsideTransition: { _ in changes() })
        } else {
            UIView.animate(withDuration: keyboardAnimationDuration, delay: 0, options: keyboardAnimationOptions, animations: changes)
        }
    }

    func setToolbarVisible(_ visible: Bool) {
        guard toolbarVisible != visible else { return }
        toolbarVisible = visible
        animateKeyboardChange {
            self.invalidateIntrinsicContentSize()
            self.superview?.layoutIfNeeded()
            self.updateTerminalLayout()
        }
    }

    private var keyboardGap: CGFloat {
        if Self.isCustom { return 8 }
        return 0
    }
    var pinnedPanelHeight: CGFloat {
        guard keyboardGap > 0, symbolsPinned, let panel = symbolPanel, !panel.isHidden else { return 0 }
        return panel.bounds.height + 8
    }
    func pinnedPanelTop(in window: UIWindow) -> CGFloat? {
        guard keyboardGap > 0, symbolsPinned, let panel = symbolPanel, !panel.isHidden, let panelWindow = panel.window else { return nil }
        return window.convert(panel.convert(panel.bounds, to: panelWindow), from: panelWindow).minY
    }
    func containsKeyboardGap(_ point: CGPoint) -> Bool {
        keyboardGap > 0 && bounds.contains(point) && point.y >= glass.frame.maxY
    }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: toolbarVisible ? (nativeToolbar == nil ? 45 + keyboardGap : 40) : 0) }

    override func systemLayoutSizeFitting(_ targetSize: CGSize) -> CGSize {
        CGSize(width: bounds.width, height: intrinsicContentSize.height)
    }

    func closeSymbols(duration: TimeInterval = 0.2, options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]) {
        guard let panel = symbolPanel else { return }
        for tap in outsideTaps { tap.view?.removeGestureRecognizer(tap) }
        outsideTaps = []
        symbolPanel = nil; symbolCells = []; symbolFaces = []
        symbolSelection = nil
        symbolsPinned = false
        symbolItem?.toolbarSelected = false
        panel.isUserInteractionEnabled = false
        let panelGlass = panel.subviews.first as? UIVisualEffectView
        let content = panel.subviews.filter { !($0 is UIVisualEffectView) }
        UIView.animate(withDuration: duration, delay: 0, options: options) {
            panelGlass?.effect = nil
            content.forEach { $0.alpha = 0 }
            if !UIAccessibility.isReduceMotionEnabled { panel.transform = CGAffineTransform(translationX: 0, y: 6) }
            self.setNeedsLayout()
            self.layoutIfNeeded()
            self.updateTerminalLayout()
        } completion: { _ in
            panel.removeFromSuperview()
        }
    }

    private func chooseSymbol(_ value: String, entry: UIBarButtonItem? = nil, keepingPanelOpen: Bool = false) {
        if !keepingPanelOpen { closeSymbols() }
        else {
            symbolSelection = nil
            symbolCells.forEach { $0.isSelected = false }
        }
        insertSymbol?(value, entry)
    }

    private func toggleSymbols() {
        if symbolsPinned { closeSymbols() } else { pinSymbols() }
    }

    private var rotationLandscape: Bool?

    func prepareForRotation(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        rotationLandscape = size.width > size.height
        coordinator.animate(alongsideTransition: { _ in
            self.setNeedsLayout()
            self.layoutIfNeeded()
        })
    }

    private var landscapePanel: Bool {
        rotationLandscape ?? (traitCollection.verticalSizeClass == .compact || (window.map { $0.bounds.width > $0.bounds.height } ?? false))
    }
    private var panelColumns: Int { landscapePanel ? 12 : 8 }
    private var panelRows: Int { landscapePanel ? 2 : 3 }

    private func panelFrame() -> CGRect {
        guard let window else { return .zero }
        let bar = glass.convert(glass.bounds, to: window)
        let width = (landscapePanel ? bar.width * 12 / 8 : bar.width) + 6
        let height = CGFloat(panelRows) * 44 + 6
        return CGRect(x: bar.midX - width / 2, y: bar.minY - height - 8, width: width, height: height)
    }

    private func updateTerminalLayout() {
        guard let scene = outsideWindow?.windowScene?.delegate as? SceneDelegate else { return }
        var ancestor = scene.terminalView?.superview
        while let view = ancestor, !(view is TerminalContainerView) { ancestor = view.superview }
        guard let container = ancestor else { return }
        container.setNeedsLayout()
        container.layoutIfNeeded()
    }

    private func pinSymbols() {
        guard #available(iOS 26, *), !symbolsPinned, let item = symbolItem, let window else { return }
        symbolsPinned = true; item.toolbarSelected = true
        let panel = UIView()
        let panelGlass = UIVisualEffectView()
        panelGlass.effect = UIGlassEffect(style: .regular)
        panel.cornerConfiguration = .uniformCorners(radius: .fixed(22))
        panelGlass.cornerConfiguration = .uniformCorners(radius: .fixed(22))
        panel.frame = panelFrame()
        panelGlass.frame = panel.bounds
        panelGlass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.addSubview(panelGlass)
        symbolCells = item.entries.prefix(24).enumerated().map { index, entry in
            let value = entry.value
            let cell = UIButton(type: .system)
            let face = UIView()
            face.cornerConfiguration = .corners(radius: .containerConcentric(minimum: 8))
            face.isUserInteractionEnabled = false
            cell.setTitle(value, for: .normal)
            cell.configurationUpdateHandler = { [weak self] button in
                guard let self else { return }
                let base = TerminalFonts.font(named: self.symbolFontName, size: 20) ?? UIFont.monospacedSystemFont(ofSize: 20, weight: .medium)
                let descriptor = base.fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.medium.rawValue]])
                let font = UIFont(descriptor: descriptor, size: 20)
                var configuration = UIButton.Configuration.plain()
                configuration.title = value
                configuration.contentInsets = .zero
                let selected = button.isSelected || button.isHighlighted
                let foreground: UIColor = selected ? .white : .label
                configuration.baseForegroundColor = foreground
                face.backgroundColor = selected ? .systemBlue : UIColor { traits in
                    let fill = UIColor.quaternarySystemFill.resolvedColor(with: traits)
                    return traits.userInterfaceStyle == .light ? fill.withAlphaComponent(fill.cgColor.alpha * 2) : fill
                }
                configuration.background.backgroundColor = .clear
                configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                    var attributes = attributes
                    attributes.font = font
                    attributes.foregroundColor = foreground
                    return attributes
                }
                button.configuration = configuration
            }
            let name = Self.symbolNames[value] ?? value
            cell.accessibilityLabel = name
            cell.accessibilityIdentifier = "symbol-cell-" + name
            cell.frame = CGRect(x: 3 + CGFloat(index % panelColumns) * (panel.bounds.width - 6) / CGFloat(panelColumns), y: 3 + CGFloat(index / panelColumns) * 44, width: (panel.bounds.width - 6) / CGFloat(panelColumns), height: 44)
            cell.addAction(UIAction { [weak self] _ in self?.chooseSymbol(value, entry: entry.item, keepingPanelOpen: true) }, for: .touchUpInside)
            cell.addTarget(self, action: #selector(keyTouchDown), for: .touchDown)
            face.frame = cell.frame.insetBy(dx: 3, dy: 3)
            panel.addSubview(face)
            symbolFaces.append(face)
            panel.addSubview(cell)
            return cell
        }
        window.addSubview(panel); symbolPanel = panel
        var windows = [window]
        if let outsideWindow, outsideWindow !== window { windows.append(outsideWindow) }
        for host in windows {
            let outside = UITapGestureRecognizer(target: self, action: #selector(dismissSymbolsOutside))
            outside.delegate = self
            outside.cancelsTouchesInView = true
            host.addGestureRecognizer(outside); outsideTaps.append(outside)
        }
        let effect = panelGlass.effect
        panelGlass.effect = nil
        let content = panel.subviews.filter { !($0 is UIVisualEffectView) }
        content.forEach { $0.alpha = 0 }
        panel.transform = UIAccessibility.isReduceMotionEnabled ? .identity : CGAffineTransform(translationX: 0, y: 6)
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]) {
            panelGlass.effect = effect; content.forEach { $0.alpha = 1 }; panel.transform = .identity
            self.setNeedsLayout()
            self.layoutIfNeeded()
            self.updateTerminalLayout()
        }
        if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .layoutChanged, argument: symbolCells.first) }
    }

    @objc private func dismissSymbolsOutside() { closeSymbols() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        outsideTaps.contains(where: { $0 === gestureRecognizer || $0 === other })
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard outsideTaps.contains(where: { $0 === gestureRecognizer }) else { return true }
        if let panel = symbolPanel, panel.bounds.contains(touch.location(in: panel)) { return false }
        if let key = symbolItem?.customView, key.bounds.contains(touch.location(in: key)) { return false }
        // A bar key keeps its own touch and still closes the panel.
        if glass.frame.contains(touch.location(in: self)) {
            DispatchQueue.main.async { [weak self] in self?.closeSymbols() }
            return false
        }
        return true
    }

    @objc private func symbolTouch(_ sender: UILongPressGestureRecognizer) {
        guard let key = sender.view, let window else { return }
        let point = sender.location(in: window)
        let delta = CGPoint(x: point.x - symbolStart.x, y: point.y - symbolStart.y)
        if sender.state == .began {
            symbolStart = point
            symbolSelection = nil; symbolWasPinned = symbolsPinned; symbolArmed = false
            (key as? UIButton)?.isHighlighted = true
        } else if sender.state == .changed {
            if delta.y <= -12 && abs(delta.y) > abs(delta.x) { symbolArmed = true; pinSymbols() }
            guard let panel = symbolPanel else { return }
            let local = sender.location(in: panel)
            let returned = key.bounds.contains(sender.location(in: key))
            let selection: Int? = !symbolArmed || returned || delta.y >= 0 ? nil : min(panelRows - 1, max(0, Int(floor((local.y - 3) / 44)))) * panelColumns + min(panelColumns - 1, max(0, Int(floor((local.x - 3) / ((panel.bounds.width - 6) / CGFloat(panelColumns))))))
            let validSelection = selection.flatMap { $0 < symbolCells.count ? $0 : nil }
            if validSelection != symbolSelection {
                symbolSelection = validSelection
                if validSelection != nil { UISelectionFeedbackGenerator().selectionChanged() }
                for (index, cell) in symbolCells.enumerated() {
                    cell.isSelected = validSelection == index
                }
            }
        } else if sender.state == .ended {
            if delta.y >= 12 && delta.y > abs(delta.x) {
                chooseSymbol(".", entry: symbolItem?.entries.first { $0.value == "." }?.item)
            } else if let selected = symbolSelection, let item = symbolItem, item.entries.indices.contains(selected) {
                chooseSymbol(item.entries[selected].value, entry: item.entries[selected].item)
            } else if hypot(delta.x, delta.y) < 12 || (symbolsPinned && key.bounds.contains(sender.location(in: key))) {
                if symbolWasPinned { closeSymbols() } else { pinSymbols() }
            } else { closeSymbols() }
            (key as? UIButton)?.isHighlighted = false
        } else if sender.state == .cancelled || sender.state == .failed {
            closeSymbols(); (key as? UIButton)?.isHighlighted = false
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Absorb the keyboard gap without forwarding touches to the keys.
        if containsKeyboardGap(point) { return self }
        return super.hitTest(point, with: event)
    }

    private func title(_ button: UIBarButtonItem) -> String? {
        if let possibleTitles = button.possibleTitles {
            for attemptedTitle in possibleTitles {
                if (attemptedTitle.count > 0) {
                    return attemptedTitle
                }
            }
        }
        return button.title
    }

    private func singleArrow(title: String?) -> Bool {
        return ((title == "up") || (title == "down") || (title == "left") || (title == "right"))
    }
    private func doubleArrow(title: String?) -> Bool {
        return ((title == "up.down") || (title == "left.right"))
    }

    private func isArrow(title: String?) -> Bool {
        return singleArrow(title: title) || doubleArrow(title: title) || (title == "up.down.left.right")
    }

    private func verticalArrow(title: String?) -> Bool {
        return (title == "up" || title == "down" || title == "up.down" || title == "up.down.left.right")
    }
    private func horizontalArrow(title: String?) -> Bool {
        return (title == "left" || title == "right" || title == "left.right" || title == "up.down.left.right")
    }
    
    private func accessibilityLabel(arrow: String) -> String {
        switch arrow {
        case "up.down":
            return "Up and down arrows"
        case "left.right":
            return "Left and right arrows"
        case "up.down.left.right":
            return "Arrows"
        default:
            return arrow
        }
    }
    
    private func imageSystemName(arrow: String) -> String {
        switch arrow {
        case "up.down":
            return "arrow.up.and.down"
        case "left.right":
            return "arrow.left.and.right"
        case "up.down.left.right":
            return "arrow.up.and.down.and.arrow.left.and.right"
        default:
            return "arrow." + arrow
        }
    }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let nativeToolbar { nativeToolbar.frame = bounds; return }
            var visible = keys.filter { item in
                if #available(iOS 16, *) { return !item.isHidden }
                return true
            }
            let outerPadding: CGFloat = 18
            let fullWidthGrid = keyboardGap > 0
            let gridBounds = fullWidthGrid ? bounds.inset(by: safeAreaInsets) : bounds
            let width = fullWidthGrid ? min(max(0, gridBounds.width - 16), landscapePanel && keys.contains(where: { $0 is PhoneSymbolItem }) ? min(8 * 48.25, max(0, (gridBounds.width - 6) * 8 / 12)) : .greatestFiniteMagnitude) : min(CGFloat(visible.count) * 44 + outerPadding * 2, max(0, bounds.width - 16))
            var pasteSize = CGSize.zero
            if #available(iOS 16, *), let paste = visible.compactMap(\.customView).first(where: { $0 is UIPasteControl }) {
                pasteSize = paste.intrinsicContentSize
                if pasteSize.width <= 0 || pasteSize.height <= 0 { pasteSize = paste.sizeThatFits(.zero) }
                if pasteSize.width <= 0 || pasteSize.height <= 0 { pasteSize = CGSize(width: 41, height: 35) }
            }
            glass.frame = CGRect(x: gridBounds.midX - width / 2, y: 0, width: width, height: max(45, pasteSize.height + 10))
            guard !visible.isEmpty else { return }
            let slots = max(1, min(visible.count, Int((width - outerPadding * 2) / 28)))
            // if there are too many buttons, start by hiding the showBrowser button:
            // (and possibly the "connect" button later on)
            if (internalBrowserStarted && (visible.count > slots)) {
                // recompute "visible":
                visible = keys.filter { item in
                    if #available(iOS 16, *) { return (title(item) != "showBrowser") && !item.isHidden }
                    return true
                }
            }
            // Next step: count the arrows, make them merge
            // Original position and values for the changed buttons (at most two)
            var changedButtons: [UIBarButtonItem?] = [nil, nil]
            var originalButtonsLabels: [String?] = [nil, nil]
            var originalButtonsImages: [UIImage?] = [nil, nil]
            // restore the arrows callback directions to the original values:
            // (because we potentially changed them if overflow)
            for button in visible {
                if let gesture = button.toolbarView?.gestureRecognizers?.compactMap({ $0 as? PrecisionArrowGesture }).first,
                   let label = title(button) {
                    button.accessibilityLabel = accessibilityLabel(arrow: label)
                    let image = UIImage(systemName: imageSystemName(arrow: label))
                    button.image = image
                    gesture.restingImage = image
                    gesture.directions = combinedArrowDirections[title(button) ?? ""] ?? []
                }
            }
            if (visible.count > slots) {
                // There are still too many buttons
                let arrows = visible.filter { isArrow(title: title($0)) }
                let fourArrows = visible.filter { (title($0) == "up.down.left.right") }
                if (fourArrows.count > 0) && (arrows.count > 1) {
                    // There is already a four-arrows button and there are *other* arrow buttons
                    // Just remove all of them:
                    visible.removeAll(where: { (singleArrow(title: title($0)) || doubleArrow(title: title($0))) })
                    // If there are multiple four-arrow buttons, this will leave them in place (but why would you do that?)
                } else {
                    var firstVerticalButton = -1
                    var firstHorizontalButton = -1
                    var firstArrowButton = -1
                    if (arrows.count >= 1) {
                        for k in 0..<visible.count {
                            let button = visible[k]
                            if (firstVerticalButton < 0) && verticalArrow(title: title(button)) {
                                firstVerticalButton = k
                            }
                            if (firstHorizontalButton < 0) && horizontalArrow(title: title(button))  {
                                firstHorizontalButton = k
                            }
                            if (firstHorizontalButton >= 0) && (firstVerticalButton >= 0) {
                                break
                            }
                        }
                        firstArrowButton = min(firstVerticalButton, firstHorizontalButton)
                        if (firstArrowButton < 0) {
                            if (firstVerticalButton >= 0) {
                                firstArrowButton = firstVerticalButton
                            } else if (firstHorizontalButton >= 0) {
                                firstArrowButton = firstHorizontalButton
                            }
                        }
                        if (arrows.count >= 4) && (visible.count - slots <= (arrows.count - 2)) && (firstVerticalButton > 0) && (firstHorizontalButton > 0) {
                            // There are at least 4 arrow buttons and we can fit everything by reducing them to two:
                            // Switch to two double-arrow buttons:
                            changedButtons[0] = visible[firstVerticalButton]
                            originalButtonsLabels[0] = title(changedButtons[0]!)
                            originalButtonsImages[0] = changedButtons[0]?.image
                            visible[firstVerticalButton].image = UIImage(systemName: "arrow.up.and.down")
                            visible[firstVerticalButton].possibleTitles = ["", "up.down"]
                            visible[firstVerticalButton].title = nil
                            visible[firstVerticalButton].accessibilityLabel = "Up and down arrows"
                            if let gesture = changedButtons[0]?.toolbarView?.gestureRecognizers?.compactMap({ $0 as? PrecisionArrowGesture }).first {
                                gesture.restingImage = visible[firstVerticalButton].image
                                gesture.directions = combinedArrowDirections["up.down"] ?? []
                            }
                            changedButtons[1] = visible[firstHorizontalButton]
                            originalButtonsLabels[1] = title(changedButtons[1]!)
                            originalButtonsImages[1] = changedButtons[1]?.image
                            visible[firstHorizontalButton].image = UIImage(systemName: "arrow.left.and.right")
                            visible[firstHorizontalButton].possibleTitles = ["", "left.right"]
                            visible[firstHorizontalButton].title = nil
                            visible[firstVerticalButton].accessibilityLabel = "Left and right arrows"
                            if let gesture = changedButtons[1]?.toolbarView?.gestureRecognizers?.compactMap({ $0 as? PrecisionArrowGesture }).first {
                                gesture.restingImage = visible[firstHorizontalButton].image
                                gesture.directions = combinedArrowDirections["left.right"] ?? []
                            }
                            visible.removeAll(where: { singleArrow(title: title($0)) })
                        } else {
                            // Either we only have two arrow buttons or we need to gain more than two slots:
                            // -> insert a four-arrow button, remove everything else:
                            // create a single 4-arrows button
                            // start from visible, insert an up.down.left.right button, then remove the others
                            if (firstArrowButton > 0) { // This test should not be necessary
                                changedButtons[0] = visible[firstArrowButton]
                                originalButtonsLabels[0] = title(changedButtons[0]!)
                                originalButtonsImages[0] = changedButtons[0]?.image
                                visible[firstArrowButton].image = UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                                visible[firstArrowButton].possibleTitles = ["", "up.down.left.right"]
                                visible[firstArrowButton].title = nil
                                if let gesture = changedButtons[0]?.toolbarView?.gestureRecognizers?.compactMap({ $0 as? PrecisionArrowGesture }).first {
                                    gesture.restingImage = visible[firstArrowButton].image
                                    gesture.directions = combinedArrowDirections["up.down.left.right"] ?? []
                                }
                                // remove all the other arrow buttons:
                                visible.removeAll(where: { (singleArrow(title: title($0)) || doubleArrow(title: title($0))) })
                            }
                        }
                    }
                }
            }
            // After that: if the four-direction arrow is inside the "more" menu,
            // move it to just before the "more" menu (and remove it)
            let overflow = visible.count > slots
            var shown = Array(visible.prefix(overflow ? slots - 1 : slots))
            var extraButtons = visible.dropFirst(shown.count)
            // Are the arrows in "shown"?
            if overflow && slots > 2 {
                // if we're still overflowing, arrows must be four-arrow buttons
                if shown.filter({ isArrow(title: title($0)) }).isEmpty && !extraButtons.filter({ isArrow(title: title($0)) }).isEmpty {
                    // There are no arrow buttons being shown, and there are arrow buttons in extraButtons
                    // take the last button from shown, place it in extraButtons, replace it with the arrowbutton from extraButtons
                    shown = Array(visible.prefix(slots - 2))
                    extraButtons = visible.dropFirst(shown.count)
                    var arrowButtonPosition = -1
                    for k in 0..<extraButtons.count {
                        if title(extraButtons[shown.count+k]) == "up.down.left.right" {
                            arrowButtonPosition = shown.count+k
                            break
                        }
                    }
                    if (arrowButtonPosition > 0) {
                        shown.append(extraButtons[arrowButtonPosition])
                        extraButtons.removeAll(where: { isArrow(title: title($0)) })
                    }
                }
            }
            for item in keys { item.customView?.isHidden = !shown.contains(where: { $0 === item }) }
            let padding = fullWidthGrid ? 0 : outerPadding
            let pitch = (width - padding * 2) / CGFloat(slots)
            let firstSlot = glass.frame.minX + padding
            more.isHidden = !overflow
            if overflow {
                more.frame = CGRect(x: firstSlot + CGFloat(slots - 1) * pitch, y: 0, width: pitch, height: glass.bounds.height)
                more.menu = UIMenu(children: extraButtons.map { item -> UIMenuElement in
                    if let menu = item.menu { return menu }
                    if let group = item as? PhoneSymbolItem {
                        return UIMenu(title: "Symbols", children: group.entries.map { entry in
                            UIAction(title: Self.symbolNames[entry.value] ?? entry.value) { [weak self] _ in self?.chooseSymbol(entry.value, entry: entry.item) }
                        })
                    }
                    if let action = item.primaryAction { return action }
                    return UIAction(title: item.accessibilityLabel ?? item.title ?? "Key", image: item.image) { [weak item] _ in
                        guard let item, let action = item.action else { return }
                        UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
                    }
                })
            }
            for (index, item) in shown.enumerated() {
                guard let key = item.customView else { continue }
                let slot = CGRect(x: firstSlot + CGFloat(index) * pitch, y: 0, width: pitch, height: glass.bounds.height)
                if #available(iOS 16, *), key is UIPasteControl {
                    key.frame = CGRect(x: slot.midX - pasteSize.width / 2, y: slot.midY - pasteSize.height / 2, width: pasteSize.width, height: pasteSize.height)
                } else { key.frame = slot }
                key.accessibilityLabel = item.accessibilityLabel ?? item.title
                key.accessibilityIdentifier = item.accessibilityIdentifier
                key.accessibilityValue = item.accessibilityValue
                if let actions = item.accessibilityCustomActions { key.accessibilityCustomActions = actions }
                if let button = key as? UIButton {
                    button.menu = item.menu
                    button.showsMenuAsPrimaryAction = item.menu != nil
                    let image = item.image?.withConfiguration(Self.symbolConfiguration)
                    let title = item.title
                    let control = item.possibleTitles?.contains("control") == true
                    let foreground: UIColor = item is PhoneSymbolItem ? .label : (item.toolbarSelected ? (control ? .systemBackground : tintColor) : .label)
                    let labelFontSize: CGFloat = 16
                    var configuration = UIButton.Configuration.plain()
                    configuration.title = image == nil ? title : nil
                    configuration.image = image
                    configuration.preferredSymbolConfigurationForImage = Self.symbolConfiguration
                    configuration.baseForegroundColor = foreground
                    configuration.contentInsets = NSDirectionalEdgeInsets.zero
                    configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                        var attributes = attributes
                        attributes.font = .systemFont(ofSize: labelFontSize, weight: .semibold)
                        attributes.foregroundColor = foreground
                        return attributes
                    }
                    configuration.background.backgroundColor = item.toolbarSelected ? (control ? .label : (item is PhoneSymbolItem ? .tertiarySystemFill : tintColor.withAlphaComponent(0.25))) : .clear
                    configuration.background.backgroundInsets = NSDirectionalEdgeInsets(top: 5, leading: (pitch - min(pitch, pasteSize.width > 0 ? pasteSize.width : 40)) / 2, bottom: 5, trailing: (pitch - min(pitch, pasteSize.width > 0 ? pasteSize.width : 40)) / 2)
                    configuration.background.cornerRadius = (glass.bounds.height - 10) / 2
                    button.configuration = configuration
                    button.isSelected = item.toolbarSelected
                    button.accessibilityTraits = item.toolbarSelected ? [.button, .selected] : .button
                }
            }
            // Here, restore the original values for the edited buttons (if any)
            if let button = changedButtons[0] {
                let label = originalButtonsLabels[0] ?? "up"
                button.possibleTitles = ["", label]
                button.accessibilityLabel = accessibilityLabel(arrow: label)
                button.image = originalButtonsImages[0]
            }
            if let button = changedButtons[1] {
                let label = originalButtonsLabels[1] ?? "left"
                button.possibleTitles = ["", label]
                button.accessibilityLabel = accessibilityLabel(arrow: label)
                button.image = originalButtonsImages[1]
            }
            if symbolsPinned, let panel = symbolPanel {
                let previousHeight = panel.bounds.height
                if let window, panel.window !== window { window.addSubview(panel) }
                let layoutPanel = {
                    panel.frame = self.panelFrame()
                    for (index, cell) in self.symbolCells.enumerated() {
                        cell.frame = CGRect(x: 3 + CGFloat(index % self.panelColumns) * (panel.bounds.width - 6) / CGFloat(self.panelColumns), y: 3 + CGFloat(index / self.panelColumns) * 44, width: (panel.bounds.width - 6) / CGFloat(self.panelColumns), height: 44)
                        self.symbolFaces[index].frame = cell.frame.insetBy(dx: 3, dy: 3)
                    }
                    if panel.bounds.height != previousHeight { self.updateTerminalLayout() }
                }
                if let coordinator = outsideWindow?.rootViewController?.transitionCoordinator {
                    coordinator.animate(alongsideTransition: { _ in layoutPanel() })
                } else {
                    layoutPanel()
                }
            }
        }
}

#if ASHELL_WORKERS
// Quick Look reopens URLs asynchronously. Snapshot the Worker's open file,
// never a path supplied by a guest or a different window.
@_cdecl("ashell_preview_file")
public func previewWorkerFile(_ ticket: UInt64, _ fd: Int32, _ reply: @escaping @convention(block) (Int32) -> Void) {
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(fd, F_GETPATH, &path) == 0 else { return reply(errno) }
    let name = URL(fileURLWithPath: String(cString: path)).lastPathComponent
    guard !name.isEmpty, name != ".", name != ".." else { return reply(EINVAL) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    guard mkdir(directory.path, 0o700) == 0 else { return reply(errno) }
    let url = directory.appendingPathComponent(name)
    guard fclonefileat(fd, AT_FDCWD, url.path, 0) == 0 else {
        let error = errno
        try? FileManager.default.removeItem(at: directory)
        return reply(error)
    }
    DispatchQueue.main.async {
        for scene in UIApplication.shared.connectedScenes {
            guard let delegate = scene.delegate as? SceneDelegate,
                  let context = delegate.shellContext,
                  ashell_scene_owns_wasm_ticket(context.bytes, ticket) else { continue }
            return reply(delegate.showPreview(url, temporaryDirectory: directory))
        }
        try? FileManager.default.removeItem(at: directory)
        reply(ENOTTY)
    }
}
#endif

class SceneDelegate: UIViewController, UIWindowSceneDelegate, WKNavigationDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate, UIPopoverPresentationControllerDelegate, UIFontPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate, UIDocumentInteractionControllerDelegate, UIGestureRecognizerDelegate, TerminalViewDelegate {
    var window: UIWindow?
    var screen: UIScreen?
    var windowScene: UIWindowScene?
    var terminalView: TerminalView?
    var webView: WKWebView? // webView for browsing and executing webAssembly
    // variables for WebAssembly execution
    // TODO: remove all references to stdinString
    var stdinString: String = ""
    var commandsStack: [javascriptCommand?] = []
    private var webAssemblyChildren: Set<pid_t> = []
    private var webAssemblyPipeHandles: [Int32: Int32] = [:]
    private var webAssemblyNextPipeHandle: Int32 = 3
    private var webAssemblyPipeReply: ((String?) -> Void)?
    #if HERDR_EMBEDDED
    private var webAssemblyTerminalBroker: (any NSObjectProtocol & AShellSpawnBrokerWire)?
    private var webAssemblyTerminalDraining = false
    #endif
    private static let webAssemblyPipeLimit = 128
    private static let webAssemblyPipeIOSize = 4096
    private var webAssemblyProcessDirectory: String?
    private var webAssemblyProcessGeneration: UInt64 = 0
    var resultStack: [Int32?] = []
    var javascriptRunning = false // We can't execute JS while we are already executing JS.
    var executeWebAssemblyCommandsRunning = false // We can't execute JS while we are already executing JS.
    // copies of thread_std*, used when executing webAssembly
    var thread_stdin_copy: UnsafeMutablePointer<FILE>? = nil
    var thread_stdout_copy: UnsafeMutablePointer<FILE>? = nil
    var thread_stderr_copy: UnsafeMutablePointer<FILE>? = nil
    // for when a webAssembly command returns:
    var currentDispatchGroup: DispatchGroup? = nil
    // for document picker and font picker:
    var pickerDispatchGroup = DispatchGroup()
    var errorCode:Int32 = 0
    var errorMessage: String = ""
    
    var contentView: ContentView?
    // history of commands used:
    var history: [String] = []
    var historyPosition = 0
    // history of commands started inside the command
    var commandHistory: [String] = []
    var commandHistoryPosition = 0
    // if we run the same command twice, keep the history:
    var lastCommand = ""
    var width = 80
    var height = 80
    var stdout_active = false
    var stdout_button_active = false
    var persistentIdentifier: String? = nil
    // ios_system indexes scene sessions by address and borrows this buffer.
    var shellContext: NSData? = nil
    var stdin_file: UnsafeMutablePointer<FILE>? = nil
    var stdin_file_input: FileHandle? = nil
    var commandTerminalInput: FileHandle? = nil
    var stdout_file: UnsafeMutablePointer<FILE>? = nil
    var tty_file: UnsafeMutablePointer<FILE>? = nil
    var tty_file_input: FileHandle? = nil
    var timer = Timer()               // timer for scheduled execution of commands
    var webAssemblyTimer = Timer()    // timer for pinging the webassembly interpreter
    var activateButtonsTimer = Timer()// timer for activating the long-press gesture for buttons
    var continuousButtonTimer = Timer() // timer for the long-press gesture itself.
    // VoiceOver:
    var readContentTimer = Timer()      // timer to get the screen output for VoiceOver
    var lastKeyboardInput: String = ""  // last key entered on the keyboard, to avoid VoiceOver echo
    //
    var scheduledCommand = ""         // the command that is scheduled to run
    var scheduleInterval: Float = 0.0       // the interval for execution
    var lastExecution: Date = .distantPast  // the last time the command was executed
    var nextExecution: Date = .distantFuture  // the next time the command is scheduled to be executed
    private let commandQueue = DispatchQueue(label: "executeCommand", qos: .utility) // low priority, for executing commands
    // Buttons and toolbars:
    var controlOn = false;
    // control codes:
    let interrupt = "\u{0003}"  // control-C, used to kill the process
    let endOfTransmission = "\u{0004}"  // control-D, used to signal end of transmission
    let tabulation = "\u{0009}"  // control-D, used to signal end of transmission
    let escape = "\u{001B}"
    let deleteBackward = "\u{007F}"
    let carriageReturn = "\u{000D}" // carriage return
    // Are we editing a file?
    var closeAfterCommandTerminates = false
    var resetDirectoryAfterCommandTerminates = ""
    private var intentSessionsSeen = (generation: 0, active: false) // only used on commandQueue
    var currentCommand = "" {
        didSet {
            guard currentCommand != oldValue else { return }
            let isTmux = currentCommand == "tmux" || currentCommand.hasPrefix("tmux ")
            // Command lifecycle changes can arrive from commandQueue. Keep gesture state on main.
            DispatchQueue.main.async { [weak self] in
                self?.tmuxTouchWheelCommand = isTmux
                self?.tmuxTouchWheelMode = .off
            }
        }
    }
    private let interactiveCommandRestoration = InteractiveCommandRestoration()
    var interactiveCommandRunning = true
    //
    var windowPrintedContent = ""
    var windowHistory = ""
    var pid: pid_t = 0
    private var selectedFont = ""
    private var fontSelectionCompleted = DispatchSemaphore(value: 0)
    // Store these for session restore:
    var currentDirectory = ""
    var previousDirectory = ""
    // Store cancelalble instances
    var cancellables = Set<AnyCancellable>()
    // Customizable user interface:
    var terminalFontSize: Float?
    var terminalFontName: String?
    var terminalThemeName = ""
    var terminalTheme: TerminalTheme? {
        didSet {
            if (oldValue == nil) != (terminalTheme == nil) {
                DispatchQueue.main.async {
                    if self.terminalPromptName != "custom" { self.refreshPrompt() }
                }
            }
        }
    }
    var terminalBackgroundColor: UIColor?
    var terminalForegroundColor: UIColor?
    var terminalCursorColor: UIColor?
    var terminalCursorShape: String?
    var terminalFontLigature: String?
    var basicCharWidth = 0.0
    // for audio / video playback:
    var avplayer: AVPlayer? = nil
    var avcontroller: AVPlayerViewController? = nil
    var avControllerPiPEnabled = false
    private var restorePreviewFocus: (() -> Void)?
    private var restorePlayerFocus: (() -> Void)?
    // for repetitive buttons
    var continuousButtonAction = false
    var buttonFontSize: CGFloat = 19.0 // default value for iPads
    // If we introduce submenus, the abilities of editorToolbar and inputAssistantItem change.
    var leftButtonGroup: [UIBarButtonItem] = []
    var leftButtonGroups: [UIBarButtonItemGroup] = []
    var rightButtonGroup: [UIBarButtonItem] = []
    var rightButtonGroups: [UIBarButtonItemGroup] = []
    private lazy var phonePasteTarget: PhonePasteTarget = {
        let target = PhonePasteTarget()
        target.receive = { [weak self] text in
            guard let self else { return }
            self.releaseToolbarControl()
            self.confirmPaste(text)
        }
        return target
    }()
    var showToolbar: Bool { toolbarShouldBeShown && (!hardwareKeyboardOnly || hardwareToolbarOverride) }
    private var hardwareKeyboardConnected = false
    private var softwareKeyboardShown = false
    private var keyboardSizeTransition = false
    // The Simulator always reports the Mac keyboard while showing the software keyboard, so a connected keyboard alone does not hide the bar.
    private var hardwareKeyboardOnly: Bool { hardwareKeyboardConnected && !softwareKeyboardShown }
    private var hardwareToolbarOverride = false
    private var arrowTipController: UIViewController?
    private var toolbarTipController: UIViewController?
    private var arrowTipTask: Task<Void, Never>?
    private var arrowTipTaskID: UUID?
    private var arrowHUD: UIView?
    private var arrowHUDGlass: UIVisualEffectView?
    private var arrowHUDLabel: UILabel?
    private var arrowHUDDismissal: DispatchWorkItem?
    // The arrow key came from the stock phone defaults, not from the user's .toolbarDefinition.
    private var stockPhoneArrowKey = false
    let maxSubmenuLevels = 15
    var buttonRegex: [Int:String] = [:]
    var noneTag = -1
    var fontPicker = UIFontPickerViewController()
    var navigationType: WKNavigationType = .other
    var terminalPromptName = TerminalPrompts.savedName
    var lastUsedPrompt = "$"
    var extraBytes: Data? = nil
    // tap on multi-arrow buttons
    var tapPosition: CGPoint = .zero
    // initial font size for zoom action
    var zoomGestureInitialSize: Float = factoryFontSize
    // initial position for pan action
    var scrollGestureOrigin: CGPoint = .zero
    var sceneIsInForeground = false
    // command entering and autocomplete (have to be scene-specific, can't be stored in an extension):
    var autocompleteRunning = false
    var autocompleteSuggestions: [String] = []
    var autocompletePosition = 0
    var autocompleteOptions = false
    // variables for user interaction with SwiftTerm:
    var commandBeforeCursor = ""
    var commandAfterCursor = ""
    
    // Create a document picker for directories.
    private let documentPicker =
    UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    
    var screenWidth: CGFloat {
        if windowScene!.interfaceOrientation.isPortrait {
            return UIScreen.main.bounds.size.width
        } else {
            return UIScreen.main.bounds.size.height
        }
    }
    var screenHeight: CGFloat {
        if windowScene!.interfaceOrientation.isPortrait {
            return UIScreen.main.bounds.size.height
        } else {
            return UIScreen.main.bounds.size.width
        }
    }
    
    var toolbarHeight: CGFloat {
        if PhoneKeyboardToolbar.isCustom {
            // 45-point glass and an 8-point gap above the system keyboard.
            return 53
        }
        return 40
    }
    
    var isVimRunning: Bool {
        return (currentCommand.hasPrefix("vim ")) || (currentCommand == "vim") || (currentCommand.hasPrefix("jump "))
    }
    
    private func title(_ button: UIBarButtonItem) -> String? {
        if let possibleTitles = button.possibleTitles {
            for attemptedTitle in possibleTitles {
                if (attemptedTitle.count > 0) {
                    return attemptedTitle
                }
            }
        }
        return button.title
    }
    
    @objc private func insertString(_ sender: UIBarButtonItem) {
        if var title = title(sender) {
            var sendCarriageReturn = false
            if (title.hasSuffix("\n")) {
                title.removeLast("\n".count)
                sendCarriageReturn = true
            }
            // If it's termView at the front, just print the string
            if (terminalView != nil) && terminalView!.isFirstResponder {
                DispatchQueue.main.async {
                    if (title == self.deleteBackward) {
                        self.terminalView?.deleteBackward()
                    } else {
                        // NSLog("insertString: \(title)")
                        self.terminalView?.send(txt: title)
                        if (sendCarriageReturn) {
                            self.terminalView?.send(txt: "\r\n")
                        }
                    }
                }
            } else if (webView?.url != nil) {
                if (title == "\u{001B}") { // escape
                    webView?.evaluateJavaScript("var event = new KeyboardEvent('keydown', {which:27, keyCode:27, key:'Esc', code:'Esc', bubbles:true});document.activeElement.dispatchEvent(event);") { (result, error) in
                        // if let error = error { print(error) }
                        // if let result = result { print(result) }
                    }
                } else if (title == "\u{007F}") { // delete
                    webView?.evaluateJavaScript("var event = new KeyboardEvent('keydown', {which:8, keyCode:8, key:'Delete', code:'Delete', bubbles:true});document.activeElement.dispatchEvent(event);") { (result, error) in
                        // if let error = error { print(error) }
                        // if let result = result { print(result) }
                    }
                } else {
                    // editor.insert() work with ACE-editor, but not with others
                    // Still not working: control
                    // This works with CodeMirror and ACE:
                    // document.execCommand("insertText", false, "This is a test");
                    DispatchQueue.main.async {
                        self.webView?.evaluateJavaScript("document.execCommand(\"insertText\", false, \"" + title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r") + "\");") { (result, error) in
                            // if let error = error { print(error) }
                            // if let result = result { print(result) }
                        }
                        if (sendCarriageReturn) {
                            self.webView?.evaluateJavaScript("document.execCommand(\"insertText\", false, \"" + "\\r" + "\");") { (result, error) in
                                // if let error = error { print(error) }
                                // if let result = result { print(result) }
                            }
                        }
                    }
                }
            }
        }
    }
    
    // This is a bit sad, but when a menu uses a representativeItem, sender is set to that representativeItem,
    // so we have no way to know which button was pressed. Hence the multiple commands (3 * maxSubmenuLevels)
    @objc private func insertString_0(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[0])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_1(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[1])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_2(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[2])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_3(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[3])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_4(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[4])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_5(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[5])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_6(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[6])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_7(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[7])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_8(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[8])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_9(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[9])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_10(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[10])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_11(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[11])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_12(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[12])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_13(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[13])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertString_14(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertString(buttonGroup.barButtonItems[14])
            }
        }
        insertString(sender)
    }
    
    @objc private func insertCommand(_ sender: UIBarButtonItem) {
        // runs the command, and inserts on screen the result of running it. So a button can produce the current date, for example.
        if let command = title(sender) {
            // NSLog("Running button command: \(command)")
            // Get file for stdout/stderr that can be written to
            let stdin_pipe = Pipe()
            let stdin_file = fdopen(stdin_pipe.fileHandleForReading.fileDescriptor, "r")
            var stdout_pipe = Pipe()
            var stdout_file = fdopen(stdout_pipe.fileHandleForWriting.fileDescriptor, "w")
            while (stdout_file == nil) {
                stdout_pipe = Pipe()
                stdout_file = fdopen(stdout_pipe.fileHandleForWriting.fileDescriptor, "w")
            }
            // Call the following functions when data is written to stdout/stderr.
            stdout_pipe.fileHandleForReading.readabilityHandler = self.onStdoutButton
            stdout_button_active = true
            // NSLog("Streams for button: \(stdin_file)  \(stdout_file)")
            ios_setStreams(stdin_file, stdout_file, stdout_file)
            let pid = ios_fork()
            resultStack.removeAll()
            ios_system(command.decomposedStringWithCanonicalMapping)
            ios_waitpid(pid)
            ios_releaseThreadId(pid)
            // Send info to the stdout handler that the command has finished:
            let writeOpen = fcntl(stdout_pipe.fileHandleForWriting.fileDescriptor, F_GETFD)
            if (writeOpen >= 0) {
                // NSLog("write channel still open, flushing")
                fflush(stdout_file)
                // Pipe is still open, send information to close it, once all output has been processed.
                stdout_pipe.fileHandleForWriting.write(self.endOfTransmission.data(using: .utf8)!)
                while (stdout_button_active) {
                    fflush(stdout_file)
                }
            }
            do {
                try stdout_pipe.fileHandleForWriting.close()
            }
            catch {
                NSLog("Error in closing stdout_pipe in insertCommand: \(error)")
            }
        }
    }
    
    @objc private func insertCommand_0(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[0])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_1(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[1])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_2(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[2])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_3(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[3])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_4(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[4])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_5(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[5])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_6(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[6])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_7(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[7])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_8(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[8])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_9(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[9])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_10(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[10])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_11(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[11])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_12(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[12])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_13(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[13])
            }
        }
        insertCommand(sender)
    }
    
    @objc private func insertCommand_14(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return insertCommand(buttonGroup.barButtonItems[14])
            }
        }
        insertCommand(sender)
    }
    
    func sendArrow(direction: String) {
        // NSLog("Received sendArrow. direction: \(direction)")
        guard let terminalView = terminalView else { return }
        DispatchQueue.main.async {
            switch (direction) {
            case "up":
                terminalView.sendKeyUp()
            case "down":
                terminalView.sendKeyDown()
            case "left":
                terminalView.sendKeyLeft()
            case "right":
                terminalView.sendKeyRight()
            default:
                return
            }
        }
    }
    
    @objc private func releaseToolbarControl() {
        controlOn = false
        terminalView?.controlModifier = false
        webView?.evaluateJavaScript("window.controlOn = false;")
        for item in editorToolbar.items ?? [] where title(item) == "control" { item.toolbarSelected = false }
        for group in (terminalView?.inputAssistantItem.leadingBarButtonGroups ?? []) +
                     (terminalView?.inputAssistantItem.trailingBarButtonGroups ?? []) {
            for item in group.barButtonItems where title(item) == "control" { item.isSelected = false }
        }
        editorToolbar.setNeedsLayout()
    }

    @objc private func systemAction(_ sender: UIBarButtonItem) {
        defer {
            if title(sender) == "control" { (terminalView?.inputAccessoryView as? PhoneKeyboardToolbar)?.setNeedsLayout() }
        }
        if let title = title(sender) {
            if title == "hideKeyboard" {
                if PhoneKeyboardToolbar.isCustom { releaseToolbarControl() }
                hideKeyboard()
                return
            }
            if title == "paste" {
                if PhoneKeyboardToolbar.isCustom { releaseToolbarControl() }
                if let text = UIPasteboard.general.string { confirmPaste(text) }
                return
            }
            if (terminalView != nil) && terminalView!.isFirstResponder {
                switch (title) {
                case "up":
                    sendArrow(direction: title)
                case "down":
                    sendArrow(direction: title)
                case "left":
                    sendArrow(direction: title)
                case "right":
                    sendArrow(direction: title)
                case "up.down":
                    if (tapPosition.y > 0) {
                        sendArrow(direction: "down")
                    } else {
                        sendArrow(direction: "up")
                    }
                case "left.right":
                    if (tapPosition.x > 0) {
                        sendArrow(direction: "right")
                    } else {
                        sendArrow(direction: "left")
                    }
                case "up.down.left.right":
                    // NSLog("up.down.left.right: \(tapPosition.x) -- \(tapPosition.y)")
                    if abs(tapPosition.x) > abs(tapPosition.y) {
                        if (tapPosition.x > 0) {
                            sendArrow(direction: "right")
                        } else {
                            sendArrow(direction: "left")
                        }
                    } else {
                        if (tapPosition.y > 0) {
                            sendArrow(direction: "down")
                        } else {
                            sendArrow(direction: "up")
                        }
                    }
                case "copy":
                    terminalView?.copy(sender)
                case "cut":
                    terminalView?.cut(sender)
                case "control":
                    controlOn = !controlOn;
                    terminalView?.controlModifier = controlOn
                    // This has no impact on the button appearance with systemToolbar and no keyboard visible.
                    sender.isSelected = controlOn
                case "selectAll":
                    terminalView?.selectAll(sender)
                case "showBrowser":
                    activateBrowserAction()
                default:
                    break
                }
                return
            }
            
            // If we're displaying a web page, the toolbar buttons still need to work:
            var commandString: String? = nil
            if (webView?.url != nil) {
                // Standard HTML window, send keyboard event:
                switch (title) {
                case "up":
                    commandString = "var event = new KeyboardEvent('keydown', {which:38, keyCode:38, key:'Up', code:'Up', bubbles:true});document.activeElement.dispatchEvent(event);"
                case "down":
                    commandString = "var event = new KeyboardEvent('keydown', {which:40, keyCode:40, key:'Down', code:'Down', bubbles:true});document.activeElement.dispatchEvent(event);"
                case "left":
                    commandString = "var event = new KeyboardEvent('keydown', {which:37, keyCode:37, key:'Left', code:'Left', bubbles:true});document.activeElement.dispatchEvent(event);"
                case "right":
                    commandString = "var event = new KeyboardEvent('keydown', {which:39, keyCode:39, key:'Right', code:'Right', bubbles:true});document.activeElement.dispatchEvent(event);"
                case "up.down":
                    if (tapPosition.y > 0) {
                        commandString = "var event = new KeyboardEvent('keydown', {which:40, keyCode:40, key:'Down', code:'Down', bubbles:true});document.activeElement.dispatchEvent(event);"
                    } else {
                        commandString = "var event = new KeyboardEvent('keydown', {which:38, keyCode:38, key:'Up', code:'Up', bubbles:true});document.activeElement.dispatchEvent(event);"
                    }
                case "left.right":
                    if (tapPosition.x > 0) {
                        commandString = "var event = new KeyboardEvent('keydown', {which:39, keyCode:39, key:'Right', code:'Right', bubbles:true});document.activeElement.dispatchEvent(event);"
                    } else {
                        commandString = "var event = new KeyboardEvent('keydown', {which:37, keyCode:37, key:'Left', code:'Left', bubbles:true});document.activeElement.dispatchEvent(event);"
                    }
                case "up.down.left.right":
                    // NSLog("up.down.left.right: \(tapPosition.x) -- \(tapPosition.y)")
                    if abs(tapPosition.x) > abs(tapPosition.y) {
                        if (tapPosition.x > 0) {
                            commandString = "var event = new KeyboardEvent('keydown', {which:39, keyCode:39, key:'Right', code:'Right', bubbles:true});document.activeElement.dispatchEvent(event);"
                        } else {
                            commandString = "var event = new KeyboardEvent('keydown', {which:37, keyCode:37, key:'Left', code:'Left', bubbles:true});document.activeElement.dispatchEvent(event);"
                        }
                    } else {
                        if (tapPosition.y > 0) {
                            commandString = "var event = new KeyboardEvent('keydown', {which:40, keyCode:40, key:'Down', code:'Down', bubbles:true});document.activeElement.dispatchEvent(event);"
                        } else {
                            commandString = "var event = new KeyboardEvent('keydown', {which:38, keyCode:38, key:'Up', code:'Up', bubbles:true});document.activeElement.dispatchEvent(event);"
                        }
                    }
                    // These are more specific to ACE-editor:
                case "copy":
                    commandString = "editor.commands.exec('copy');"
                case "cut":
                    commandString = "editor.commands.exec('copy');editor.onCut();"
                    break
                case "selectAll":
                    commandString = "editor.selectAll();"
                case "control":
                    controlOn = !controlOn;
                    // This has no impact on the button appearance with systemToolbar and no keyboard visible.
                    sender.isSelected = controlOn
                    commandString = controlOn ? "window.controlOn = true;" : "window.controlOn = false;"
                default:
                    break
                }
                
            }
            if (commandString != nil) {
                webView?.evaluateJavaScript(commandString!) { (result, error) in
                    // if let error = error { print(error) }
                    // if let result = result { print(result) }
                }
            }
        }
    }
    
    @objc private func systemAction_0(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[0])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_1(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[1])
            }
        }
        systemAction(sender)
    }
    @objc private func systemAction_2(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[2])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_3(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[3])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_4(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[4])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_5(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[5])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_6(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[6])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_7(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[7])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_8(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[8])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_9(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[9])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_10(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[10])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_11(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[11])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_12(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[12])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_13(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[13])
            }
        }
        systemAction(sender)
    }
    
    @objc private func systemAction_14(_ sender: UIBarButtonItem) {
        if (useSystemToolbar) {
            if let buttonGroup = sender.buttonGroup {
                return systemAction(buttonGroup.barButtonItems[14])
            }
        }
        systemAction(sender)
    }
    
    
    
    @objc func receiveToolbarPaste(_ text: String) {
        confirmPaste(text)
    }

    func confirmPaste(_ text: String, intoTerminal: Bool? = nil, confirmedPaste: (() -> Void)? = nil) {
        guard !text.isEmpty else { return }
        let pasteIntoTerminal = intoTerminal ?? (terminalView?.isFirstResponder == true)
        let promptBracketed = terminalView?.getTerminal().bracketedPasteMode == true
        let send = { [weak self] in
            guard let self else { return }
            if !pasteIntoTerminal { self.webView?.paste(text) }
            else if let terminal = self.terminalView {
                if let confirmedPaste { confirmedPaste(); return }
                let bracketed = terminal.getTerminal().bracketedPasteMode
                if bracketed { terminal.send(data: Array("\u{1b}[200~".utf8)[...]) }
                terminal.send(data: Array(text.utf8)[...])
                if bracketed { terminal.send(data: Array("\u{1b}[201~".utf8)[...]) }
            }
        }
        guard pasteIntoTerminal && !promptBracketed && text.contains(where: { $0.isNewline }) else { send(); return }
        guard let root = window?.rootViewController, root.presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Paste multiple lines?", message: "Multiple lines may run shell commands.", preferredStyle: .alert)
        let finish: (Bool) -> Void = { [weak self] confirmed in
            if confirmed { send() }
            DispatchQueue.main.async {
                self?.terminalView?.becomeFirstResponder()
            }
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in finish(false) })
        alert.addAction(UIAlertAction(title: "Paste", style: .default) { _ in finish(true) })
        root.present(alert, animated: true)
    }

    func setRemoteService(_ kind: String, enabled: Bool) {
        let services = ServiceIndicators.shared
        services.controlError = nil
        if !enabled, !self.currentCommand.isEmpty, let item = services.items.first(where: { $0.kind.rawValue == kind }) {
            DispatchQueue.global(qos: .userInitiated).async { item.stop() }
            return
        }
        guard self.currentCommand.isEmpty else {
            services.controlError = "Finish the terminal command before starting a service."
            return
        }
        let command = kind == "ssh" ? (enabled ? "sshd on" : "sshd off") : (enabled ? "relay on" : "relay off")
        self.commandQueue.async {
            DispatchQueue.main.sync {
                self.terminalView?.moveToBeginningOfLine()
                self.terminalView?.feed(text: "\r\u{1b}[J")
            }
        }
        self.executeCommand(command: command)
        self.commandQueue.async {
            DispatchQueue.main.async {
                self.terminalView?.feed(text: self.commandBeforeCursor)
                self.terminalView?.saveCursorPosition()
                self.terminalView?.feed(text: self.commandAfterCursor)
                self.terminalView?.restoreCursorPosition()
            }
        }
    }

    @objc func hideKeyboard() {
        editorToolbar.closeSymbols()
        DispatchQueue.main.async {
            guard self.terminalView != nil else { return }
            if self.terminalView!.isFirstResponder {
                showKeyboardAtStartup = false
                if PhoneKeyboardToolbar.isCustom {
                    self.editorToolbar.animateKeyboardChange {
                        _ = self.terminalView!.resignFirstResponder()
                        self.editorToolbar.superview?.layoutIfNeeded()
                    }
                } else {
                    _ = self.terminalView!.resignFirstResponder()
                }
            }
        }
    }
    
    var isToolbarVisible: Bool {
        guard let terminalView = terminalView else { return false }
        if useSystemToolbar {
            return !terminalView.inputAssistantItem.leadingBarButtonGroups.isEmpty ||
                !terminalView.inputAssistantItem.trailingBarButtonGroups.isEmpty
        }
        return terminalView.inputAccessoryView === editorToolbar && editorToolbar.toolbarVisible
    }

    @objc func hideToolbar() {
        editorToolbar.closeSymbols()
        if PhoneKeyboardToolbar.isCustom, terminalView?.inputAccessoryView === editorToolbar {
            editorToolbar.setToolbarVisible(false)
            return
        }
        DispatchQueue.main.async {
            self.terminalView!.inputAccessoryView = self.emptyToolbar
            self.webView!.addInputAccessoryView(toolbar: self.emptyToolbar)
            if (useSystemToolbar) {
                self.terminalView!.inputAssistantItem.leadingBarButtonGroups = []
                self.terminalView!.inputAssistantItem.trailingBarButtonGroups = []
                self.webView!.inputAssistantItem.leadingBarButtonGroups = []
                self.webView!.inputAssistantItem.trailingBarButtonGroups = []
            }
            if PhoneKeyboardToolbar.isCustom {
                self.terminalView?.reloadInputViews()
                self.webView?.reloadInputViews()
            }
        }
    }
    
    @objc func generateToolbarButtons() {
        // check issue with screen size and pico.
        // Scan the configuration file to generate the button groups:
        // Before iOS 26, or iPads, or VoiceOver active: single-arrow button
        // TODO: iPhone Duo, iPad style is OK when opened. How to adjust?
        var configFile = Bundle.main.resourceURL?.appendingPathComponent("defaultToolbar.txt")
        // The iOS 26 phone bar starts from the phone defaults, VoiceOver included: its arrow key has named actions.
        var phoneDefaults = PhoneKeyboardToolbar.isCustom
        if let documentsUrl = try? FileManager().url(for: .documentDirectory,
                                                     in: .userDomainMask,
                                                     appropriateFor: nil,
                                                     create: true) {
            let localConfigFile = documentsUrl.appendingPathComponent(".toolbarDefinition")
            if FileManager().fileExists(atPath: localConfigFile.path) {
                configFile = localConfigFile
                phoneDefaults = false
            }
        }
        if let configFileUrl = configFile {
            if let contentOfFile = try? String(contentsOf: configFileUrl, encoding: String.Encoding.utf8) {
                stockPhoneArrowKey = phoneDefaults
                leftButtonGroup = []
                rightButtonGroup = []
                leftButtonGroups = []
                rightButtonGroups = []
                buttonRegex = [:]
                var maximumTag = 0
                var insideSubmenu = false
                var submenuLevel = 0
                var pastSeparator = false
                var activeTag = 0
                noneTag = -1
                let buttonsDefinition = contentOfFile.split(separator: "\n")
                var activeButtonGroup: [UIBarButtonItem] = []
                let configuration = PhoneKeyboardToolbar.isCustom ? PhoneKeyboardToolbar.symbolConfiguration : UIImage.SymbolConfiguration(pointSize: buttonFontSize, weight: .regular)
                for buttonLine in buttonsDefinition {
                    let trimmedButtonLine = buttonLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if (trimmedButtonLine.hasPrefix("#")) { continue } // skip comments
                    if (trimmedButtonLine.count == 0) { continue } // skip blank lines
                    // NSLog("Parsing line: \(trimmedButtonLine)")
                    if (trimmedButtonLine == "separator") { // first time: switch to next button group. After: ignored.
                        leftButtonGroup.append(contentsOf: activeButtonGroup)
                        leftButtonGroups.append(UIBarButtonItemGroup(barButtonItems: activeButtonGroup, representativeItem: nil))
                        activeButtonGroup = []
                        pastSeparator = true
                        continue
                    }
                    let regularLine = trimmedButtonLine.contains("insertString") || trimmedButtonLine.contains("systemAction") || trimmedButtonLine.contains("insertCommand")
                    if (!insideSubmenu) && ((trimmedButtonLine == "[")
                                            || ((trimmedButtonLine.hasPrefix("[=\"")) && !regularLine)
                                            || ((trimmedButtonLine.hasPrefix("[='")) && !regularLine)) {
                        // new group:
                        if (activeButtonGroup.count > 0) {
                            // start of a new group. Dump what we have so far:
                            if (pastSeparator) {
                                rightButtonGroup.append(contentsOf: activeButtonGroup)
                                rightButtonGroups.append(UIBarButtonItemGroup(barButtonItems: activeButtonGroup, representativeItem: nil))
                            } else {
                                leftButtonGroup.append(contentsOf: activeButtonGroup)
                                leftButtonGroups.append(UIBarButtonItemGroup(barButtonItems: activeButtonGroup, representativeItem: nil))
                            }
                            activeButtonGroup = []
                        }
                        insideSubmenu = true
                        submenuLevel = 0
                        if trimmedButtonLine.hasPrefix("[=") {
                            var commandRegex = trimmedButtonLine
                            commandRegex.removeFirst("[=".count)
                            if (commandRegex.first == commandRegex.last) {
                                commandRegex.removeFirst()
                                commandRegex.removeLast()
                            }
                            var foundRegexBefore = false
                            for (key, value) in buttonRegex {
                                if value == commandRegex {
                                    activeTag = key
                                    foundRegexBefore = true
                                    break
                                }
                            }
                            if (!foundRegexBefore) {
                                activeTag = maximumTag + 1
                                maximumTag = activeTag
                                // NSLog("Storing: \(commandRegex) for tag: \(activeTag)")
                                if (commandRegex == "none") {
                                    noneTag = activeTag
                                }
                                buttonRegex[activeTag] = commandRegex
                            }
                        }
                        continue
                    }
                    if insideSubmenu && trimmedButtonLine.hasPrefix("]") {
                        // end of submenu
                        var iconName = trimmedButtonLine
                        insideSubmenu = false
                        submenuLevel = 0
                        iconName.removeFirst("]".count)
                        iconName = iconName.trimmingCharacters(in: .whitespacesAndNewlines)
                        var button:UIBarButtonItem? = nil
                        if (iconName != "nil") {
                            if let systemImage = UIImage(systemName: String(iconName)) {
                                button = UIBarButtonItem(image: systemImage.withConfiguration(configuration), style: .plain, target: nil, action: nil)
                            } else {
                                button = UIBarButtonItem(title: iconName, style: .plain, target: nil, action: nil)
                            }
                        }
                        if (button != nil) {
                            // activate the sub-menus. First the special extra-keys sub-menu on iPhones (iOS 26+)
                            if (buttonRegex[activeTag] == "extraKeys") && UIDevice.current.model.hasPrefix("iPhone") {
                                if #available(iOS 26, *) {
                                    // The panel has 24 cells; a group with more entries becomes the Symbols menu below. Both list the entries that have a parameter.
                                    let groupEntries = activeButtonGroup.compactMap { item in title(item).map { (value: $0, item: item) } }
                                    if PhoneKeyboardToolbar.isCustom, !UIAccessibility.isVoiceOverRunning, true, groupEntries.count <= 24 {
                                        let symbols = PhoneSymbolItem(title: iconName, style: .plain, target: nil, action: nil)
                                        symbols.entries = groupEntries
                                        symbols.possibleTitles = ["", iconName]
                                        symbols.accessibilityLabel = "Symbols"
                                        button = symbols
                                        activeButtonGroup = [symbols]
                                    } else if PhoneKeyboardToolbar.isCustom {
                                        let symbols = activeButtonGroup.filter { title($0) == "." } + activeButtonGroup.filter { title($0) != "." }
                                        let symbolsMenu = UIBarButtonItem(title: iconName, style: .plain, target: nil, action: nil)
                                        symbolsMenu.possibleTitles = ["", iconName]
                                        symbolsMenu.accessibilityLabel = "Symbols"
                                        symbolsMenu.accessibilityCustomActions = symbols.compactMap { item in
                                            guard let value = title(item) else { return nil }
                                            return UIAccessibilityCustomAction(name: PhoneKeyboardToolbar.symbolNames[value] ?? value) { _ in
                                                guard let action = item.action else { return false }
                                                return UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
                                            }
                                        }
                                        symbolsMenu.menu = UIMenu(children: symbols.compactMap { item in
                                            guard let value = title(item) else { return nil }
                                            return UIAction(title: PhoneKeyboardToolbar.symbolNames[value] ?? value) { _ in
                                                guard let action = item.action else { return }
                                                UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
                                            }
                                        })
                                        button = symbolsMenu
                                        activeButtonGroup = [symbolsMenu]
                                    }
                                    activeTag = 0 // make it always visible, despite the label
                                }
                            } // end extraKeys case
                            button!.tag = activeTag
                            if #available(iOS 16.0, *) {
                                if (activeTag != 0) && (activeTag != noneTag) {
                                    button!.isHidden = true
                                }
                            }
                        }
                        activeTag = 0
                        if (pastSeparator) {
                            rightButtonGroup.append(contentsOf: activeButtonGroup)
                            rightButtonGroups.append(UIBarButtonItemGroup(barButtonItems: activeButtonGroup, representativeItem: activeButtonGroup.contains(where: { $0 === button }) ? nil : button))
                        } else {
                            leftButtonGroup.append(contentsOf: activeButtonGroup)
                            leftButtonGroups.append(UIBarButtonItemGroup(barButtonItems: activeButtonGroup, representativeItem: activeButtonGroup.contains(where: { $0 === button }) ? nil : button))
                        }
                        activeButtonGroup = []
                        continue
                    }
                    // We have a line with a button definition. We need to split it into 3 parts (icon, command, title)
                    let buttonPartsLine = trimmedButtonLine.components(separatedBy: .whitespaces)
                    // There are usually white parts, so we skip them and keep only the non-whites:
                    var buttonParts: [String] = []
                    var buttonCount = 0
                    for str in buttonPartsLine {
                        // command is a single string, the others can have spaces
                        if (str.count > 0) {
                            if ((str == "insertString") || (str == "systemAction") || (str == "insertCommand")) {
                                if (buttonParts.count == 0) {
                                    buttonParts.append("questionmark.app.dashed")
                                }
                                buttonParts.append(str)
                                buttonCount = 2
                            } else if (buttonCount == 0) {
                                if (buttonParts.count > 0) {
                                    buttonParts[0].append(" ")
                                    buttonParts[0].append(str)
                                } else {
                                    buttonParts.append(str)
                                }
                            } else {
                                if (buttonParts.count <= 2) {
                                    buttonParts.append(str)
                                } else {
                                    buttonParts[2].append(" ")
                                    buttonParts[2].append(str)
                                }
                            }
                        }
                    }
                    if (buttonParts.count < 2) {
                        continue
                    }
                    // How to use hierarchical UIImages. Contrast not good enough in Dec. 2022, so disabled.
                    /* var configuration: UIImage.SymbolConfiguration
                     configuration = UIImage.SymbolConfiguration(hierarchicalColor: .placeholderText)
                     */
                    // If there's no string to insert, string to insert == title
                    if (buttonParts.count == 2) {
                        buttonParts.append(buttonParts[0])
                    }
                    var action: Selector? = nil
                    if ((buttonParts[1] == "insertString") || (buttonParts[1] == "systemAction") || (buttonParts[1] == "insertCommand")) {
                        action = Selector(buttonParts[1] + ":")
                    }
                    if (action == nil) { continue }
                    if insideSubmenu && (submenuLevel < maxSubmenuLevels) {
                        action = Selector(buttonParts[1] + "_\(submenuLevel):")
                        submenuLevel += 1
                    }
                    var button: UIBarButtonItem? = nil
                    if let systemImage = UIImage(systemName: String(buttonParts[0])) {
                        button = UIBarButtonItem(image: systemImage.withConfiguration(configuration), style: .plain, target: self, action: action)
                        // so the "control" button does not output "villa":
                        if (buttonParts[1] == "systemAction") {
                            button?.accessibilityLabel = buttonParts[2] == "hideKeyboard" ? "Hide keyboard" : buttonParts[2]
                        }
                        button!.target = self
                    } else {
                        button = UIBarButtonItem(title: buttonParts[0], style: .plain, target: self, action: action)
                        button!.target = self
                    }
                    if (button == nil) { continue }
                    // Sanitize the button title before storing it:
                    if (buttonParts[1] == "insertString") {
                        button!.possibleTitles = ["", buttonParts[2].convertUnicode]
                    } else {
                        button!.possibleTitles = ["", String(buttonParts[2])]
                    }
                    if buttonParts[1] == "systemAction", buttonParts[2] == "paste" {
                        button!.accessibilityLabel = "Paste"
                    }
                    if buttonParts[1] == "systemAction", buttonParts[2] == "left.right" { button!.accessibilityLabel = "Left and right arrows" }
                    if buttonParts[1] == "systemAction", buttonParts[2] == "up.down" { button!.accessibilityLabel = "Up and down arrows" }
                    if buttonParts[0] == "tab" || buttonParts[0] == "arrow.right.to.line.alt" { button!.accessibilityLabel = "Tab" }
                    if buttonParts[0] == "ctrl" || buttonParts[0] == "chevron.up.square" { button!.accessibilityLabel = "Control" }
                    if buttonParts[0] == "esc" || buttonParts[0] == "escape" { button!.accessibilityLabel = "Escape" }
                    if PhoneKeyboardToolbar.isCustom, buttonParts[0] == "." { button!.accessibilityLabel = "Period" }
                    if PhoneKeyboardToolbar.isCustom, buttonParts[0] == "/" { button!.accessibilityLabel = "Slash" }
                    button!.tag = activeTag
                    if #available(iOS 16.0, *) {
                        if (activeTag != 0) && (activeTag != noneTag) {
                            button!.isHidden = true
                        }
                        // button to switch back to the internal web browser. Hidden until the browser is activated.
                        if (title(button!) == "showBrowser") {
                            button!.isHidden = !internalBrowserStarted
                        }
                    }
                    activeButtonGroup.append(button!)
                }
                rightButtonGroup.append(contentsOf: activeButtonGroup)
                rightButtonGroups.append(UIBarButtonItemGroup(barButtonItems: activeButtonGroup, representativeItem: nil))
            }
        }
        // An unused native toolbar takes the assistant's UIBarButtonItems on first launch on iPadOS 16/17. Populate only the toolbar that will display them, after generating the current buttons.
        if !useSystemToolbar {
            let toolbar = editorToolbar
            var items = leftButtonGroup
            if (leftButtonGroup.count == 0) {
                items = rightButtonGroup
            } else {
                var useLiquidGlass = false
                if #available(iOS 26, *) {
                    if let preference = Bundle.main.infoDictionary?["UIDesignRequiresCompatibility"] as? Bool {
                        #if DEBUG
                        NSLog("stored UIDesignRequiresCompatibility: \(preference)")
                        #endif
                        useLiquidGlass = !preference
                    }
                }
                if PhoneKeyboardToolbar.isCustom {
                    // A single capsule has no middle spacer.
                } else if useLiquidGlass {
                    NSLog("screen width: \(screenWidth) buttoncount: \(leftButtonGroup.count + rightButtonGroup.count) device: \(UIDevice.current.name) ")
                    // liquid glass makes the buttons larger, we can't have a middle space on small screens
                    // NSLog("leftButtonGroup: \(leftButtonGroup)")
                    // NSLog("rightButtonGroup: \(rightButtonGroup)")
                    if (screenWidth > 550) || (leftButtonGroup.count + rightButtonGroup.count < 7) {
                        items.append(UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: self, action: nil))
                    }
                } else {
                    items.append(UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: self, action: nil))
                }
                if (rightButtonGroup.count > 0) {
                    items.append(contentsOf: rightButtonGroup)
                }
            }
            // Assign once: a partial list without Symbols closes its pinned panel.
            toolbar.items = items
        }
    }
    
    @objc func showEditorToolbar() {
        guard !hardwareKeyboardOnly || hardwareToolbarOverride else { hideToolbar(); return }
        generateToolbarButtons()
        editorToolbar.outsideWindow = self.window
        if PhoneKeyboardToolbar.isCustom {
            editorToolbar.setToolbarVisible(true)
            if terminalView?.inputAccessoryView === editorToolbar { return }
        }
        // NSLog("leftButtonGroup: \(leftButtonGroup)")
        // NSLog("rightButtonGroup: \(rightButtonGroup)")
        DispatchQueue.main.async {
            if (useSystemToolbar) {
                self.terminalView?.inputAccessoryView = self.emptyToolbar
                self.webView?.addInputAccessoryView(toolbar: self.emptyToolbar)
                self.terminalView?.inputAssistantItem.leadingBarButtonGroups = self.leftButtonGroups
                self.terminalView?.inputAssistantItem.trailingBarButtonGroups = self.rightButtonGroups
                self.webView?.inputAssistantItem.leadingBarButtonGroups = self.leftButtonGroups
                self.webView?.inputAssistantItem.trailingBarButtonGroups = self.rightButtonGroups
            } else {
                self.terminalView?.inputAssistantItem.leadingBarButtonGroups = []
                self.terminalView?.inputAssistantItem.trailingBarButtonGroups = []
                self.webView?.inputAssistantItem.leadingBarButtonGroups = []
                self.webView?.inputAssistantItem.trailingBarButtonGroups = []
                self.terminalView?.inputAccessoryView = self.editorToolbar
                self.webView?.addInputAccessoryView(toolbar: self.editorToolbar)
            }
            self.terminalView?.reloadInputViews()
        }
    }
    
    func setToolbarShown(_ shown: Bool) {
        UserDefaults.standard.set(shown, forKey: "show_toolbar")
        toolbarShouldBeShown = shown
        hardwareToolbarOverride = shown && hardwareKeyboardConnected
        updateKeyboardToolbar()
    }

    func toggleKeyToolbar() {
        let shown = !showToolbar
        for scene in UIApplication.shared.connectedScenes {
            (scene.delegate as? SceneDelegate)?.setToolbarShown(shown)
        }
    }

    private func observeHardwareKeyboard() {
        guard PhoneKeyboardToolbar.isCustom else { return }
        hardwareKeyboardConnected = GCKeyboard.coalesced != nil
        let center = NotificationCenter.default
        center.removeObserver(self, name: .GCKeyboardDidConnect, object: nil)
        center.removeObserver(self, name: .GCKeyboardDidDisconnect, object: nil)
        center.addObserver(self, selector: #selector(keyboardConnectionChanged(_:)), name: .GCKeyboardDidConnect, object: nil)
        center.addObserver(self, selector: #selector(keyboardConnectionChanged(_:)), name: .GCKeyboardDidDisconnect, object: nil)
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification, UIResponder.keyboardWillHideNotification] {
            center.removeObserver(self, name: name, object: nil)
            center.addObserver(self, selector: #selector(softwareKeyboardChanged(_:)), name: name, object: nil)
        }
    }

    @available(iOS 17, *)
    private func closeArrowTip(reason: Tip.InvalidationReason) {
        guard let controller = arrowTipController else { return }
        arrowTipController = nil
        ArrowToolbarTip().invalidate(reason: reason)
        controller.dismiss(animated: true)
    }

    func beginKeyboardSizeTransition(with coordinator: UIViewControllerTransitionCoordinator) {
        guard PhoneKeyboardToolbar.isCustom else { return }
        // Mid-rotation frames can cover only the accessory while the software keyboard stays up; read the settled keyboard afterwards.
        keyboardSizeTransition = true
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.keyboardSizeTransition = false
            self.readSettledKeyboard()
        }
    }

    private func readSettledKeyboard() {
        var ancestor = terminalView?.superview
        while let view = ancestor, !(view is TerminalContainerView) { ancestor = view.superview }
        guard let container = ancestor else { return }
        setSoftwareKeyboardShown(container.keyboardLayoutGuide.layoutFrame.height > 100)
    }

    @objc private func softwareKeyboardChanged(_ notification: Notification) {
        // The tip points at a toolbar key that goes away with the keyboard.
        if #available(iOS 17, *), notification.name == UIResponder.keyboardWillHideNotification { closeArrowTip(reason: .tipClosed) }
        guard notification.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool ?? true else { return }
        guard !keyboardSizeTransition else { return }
        switch notification.name {
        case UIResponder.keyboardWillHideNotification:
            setSoftwareKeyboardShown(false)
        case UIResponder.keyboardDidChangeFrameNotification:
            // A frame no taller than the accessory does not prove a hardware keyboard: after unfolding an iPhone Duo the last frames cover only the accessory while the software keyboard stays up, which hid the bar. Decide from the settled guide.
            readSettledKeyboard()
        default:
            // With a hardware keyboard the frame covers at most the accessory bar, far below a software keyboard.
            let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect ?? .zero
            if frame.intersection(window?.screen.bounds ?? UIScreen.main.bounds).height > 100 { setSoftwareKeyboardShown(true) }
        }
    }

    private func setSoftwareKeyboardShown(_ shown: Bool) {
        guard shown != softwareKeyboardShown else { return }
        softwareKeyboardShown = shown
        guard hardwareKeyboardConnected else { return }
        updateKeyboardToolbar()
    }

    @objc private func keyboardConnectionChanged(_ notification: Notification) {
        guard PhoneKeyboardToolbar.isCustom else { return }
        DispatchQueue.main.async {
            self.hardwareKeyboardConnected = GCKeyboard.coalesced != nil
            self.hardwareToolbarOverride = false
            self.updateKeyboardToolbar()
        }
    }

    private func updateKeyboardToolbar() {
        if showToolbar { showEditorToolbar() } else { hideToolbar() }
    }

    // tmux also reports copy mode; a swipe keeps scrolling there, and a drag that starts sideways still selects.
    private enum TmuxTouchWheelMode: UInt8 {
        case off = 0x30, wheel = 0x31, copy = 0x32
    }

    private var tmuxTouchWheelCommand = false
    private var tmuxTouchWheelMode = TmuxTouchWheelMode.off
    private var tmuxWheelOrigin = CGPoint.zero
    private lazy var tmuxWheelGesture: UIPanGestureRecognizer = {
        let gesture = UIPanGestureRecognizer(target: self, action: #selector(sendTmuxWheel(_:)))
        gesture.maximumNumberOfTouches = 1
        gesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        gesture.delegate = self
        return gesture
    }()

    private var canSendTmuxWheel: Bool {
        guard tmuxTouchWheelMode != .off, let view = terminalView, view.allowMouseReporting, !view.hasActiveSelection else { return false }
        return view.getTerminal().mouseMode != .off
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tmuxWheelGesture { return canSendTmuxWheel }
        if gestureRecognizer.name == "toolbar-hide", editorToolbar.containsKeyboardGap(touch.location(in: editorToolbar)) { return false }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === tmuxWheelGesture else { return true }
        let velocity = tmuxWheelGesture.velocity(in: terminalView)
        return canSendTmuxWheel && abs(velocity.y) > abs(velocity.x)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        // Give the vertical swipe priority over SwiftTerm's drag only in tmux mouse mode.
        guard gestureRecognizer === tmuxWheelGesture, canSendTmuxWheel,
              other.view === terminalView, let pan = other as? UIPanGestureRecognizer else { return false }
        return pan.minimumNumberOfTouches == 1
    }

    @objc private func sendTmuxWheel(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed,
              canSendTmuxWheel, let view = terminalView else { return }
        var translation = gesture.translation(in: view)
        if gesture.state == .began {
            let point = gesture.location(in: view)
            tmuxWheelOrigin = CGPoint(x: point.x - translation.x, y: point.y - translation.y)
        }
        let terminal = view.getTerminal()
        let size = view.getOptimalFrameSize().size
        guard terminal.cols > 0, terminal.rows > 0, size.width > 0, size.height > 0 else { return }
        let cellWidth = size.width / CGFloat(terminal.cols)
        let cellHeight = size.height / CGFloat(terminal.rows)
        let steps = Int(translation.y / cellHeight)
        guard steps != 0 else { return }
        translation.y -= CGFloat(steps) * cellHeight
        gesture.setTranslation(translation, in: view)
        // Keep the wheel target in the starting cell, even if the finger crosses a pane border.
        let x = max(0, tmuxWheelOrigin.x - view.bounds.minX)
        let y = max(0, tmuxWheelOrigin.y - view.bounds.minY)
        let column = min(terminal.cols - 1, Int(x / cellWidth))
        let row = min(terminal.rows - 1, Int(y / cellHeight))
        let button = terminal.encodeButton(button: steps > 0 ? 4 : 5, release: false, shift: false, meta: false, control: false)
        for _ in 0..<abs(steps) {
            terminal.sendEvent(buttonFlags: button, x: column, y: row, pixelX: Int(x), pixelY: Int(y))
        }
    }

    private var precisionArrowOrigin = CGPoint.zero
    private var precisionArrowDirection: String?
    private var precisionArrowCount = 0
    private var precisionArrowOffAxis = false
    private var precisionArrowSince = Date()
    private var precisionArrowLast = Date()
    private var precisionArrowTimer: Timer?
    private var precisionArrowLevel = 0

    private func attachPrecisionArrow(_ item: UIBarButtonItem, view: UIView) {
        guard view.gestureRecognizers?.contains(where: { $0.name == "precision-arrow" }) != true else { return }
        if let key = view as? UIButton {
            key.removeTarget(nil, action: nil, for: .allEvents)
            key.enumerateEventHandlers { action, _, event, _ in
                if let action { key.removeAction(action, for: event) }
            }
        }
        view.gestureRecognizers?.forEach { view.removeGestureRecognizer($0) }
        let touch = PrecisionArrowGesture(target: self, action: #selector(precisionArrowTouch(_:)))
        touch.name = "precision-arrow"; touch.minimumPressDuration = 0; touch.restingImage = item.image; touch.tapMoves = !stockPhoneArrowKey
        touch.directions = combinedArrowDirections[title(item) ?? ""] ?? []
        view.addGestureRecognizer(touch); view.isExclusiveTouch = true
        if (touch.directions.count > 1) { // don't show the tip for single arrows
            showArrowTip()
        }
    }

    // Because a button can go from single arrow to combined arrow when the screen space is sparse,
    // we merged precisionArrowTouch (for combined arrows) and longPressAction (for single arrows)
    // for single arrows, continuous press = more arrows being sent, even if no movement.
    @objc private func precisionArrowTouch(_ sender: UILongPressGestureRecognizer) {
        guard let view = sender.view else { return }
        let point = sender.location(in: window)
        if sender.state == .began {
            precisionArrowTimer?.invalidate(); precisionArrowDirection = nil
            precisionArrowCount = 0; precisionArrowOrigin = point; precisionArrowOffAxis = false
            if let directions = (sender as? PrecisionArrowGesture)?.directions {
                if directions.count == 1 {
                    // single arrow button
                    self.sendArrow(direction: directions[0]) // make sure single tap works, too.
                    if (directions[0] == "up") || (directions[0] == "down") {
                        continuousButtonTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true, block: {_ in
                            self.sendArrow(direction: directions[0])
                        })
                    } else if (directions[0] == "left") || (directions[0] == "right") {
                        continuousButtonTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true, block: {_ in
                            self.sendArrow(direction: directions[0])
                        })
                    }
                }
            }
        } else if sender.state == .changed {
            // Single arrow buttons: do nothing
            if let directions = (sender as? PrecisionArrowGesture)?.directions {
                if directions.count == 1 {
                    return
                }
            }
            let delta = CGPoint(x: point.x - precisionArrowOrigin.x, y: point.y - precisionArrowOrigin.y)
            if let direction = precisionArrowDirection {
                let projection = direction == "right" ? delta.x : direction == "left" ? -delta.x : direction == "down" ? delta.y : -delta.y
                if projection <= 4 {
                    precisionArrowTimer?.invalidate(); precisionArrowDirection = nil
                    setArrowGlyph(nil, from: view)
                }
            }
            let motion = toolbarMotion(delta)
            let onAxis = (sender as? PrecisionArrowGesture)?.directions.contains(motion.direction) == true
            if precisionArrowCount == 0 && motion.arrowReady && !onAxis { precisionArrowOffAxis = true }
            if precisionArrowDirection == nil && motion.arrowReady && onAxis {
                let direction = motion.direction
                precisionArrowDirection = direction; precisionArrowSince = Date(); precisionArrowLast = Date()
                precisionArrowCount = 1; precisionArrowLevel = 0
                sendArrow(direction: direction); setArrowGlyph(direction, from: view)
                if #available(iOS 17, *) { closeArrowTip(reason: .actionPerformed) }
                UISelectionFeedbackGenerator().selectionChanged()
                showArrowHUD(direction: direction, count: 1, from: view)
                let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self, weak view] _ in
                    guard let self, let view, let direction = self.precisionArrowDirection else { return }
                    let elapsed = Date().timeIntervalSince(self.precisionArrowSince)
                    // Vertical moves are single lines, so they start later, speed up later and top out lower than horizontal ones.
                    let horizontal = direction == "left" || direction == "right"
                    let first: TimeInterval = horizontal ? 0.40 : 0.70
                    let step: TimeInterval = horizontal ? 1.0 : 1.5
                    let level = elapsed >= 2 * step ? 2 : elapsed >= step ? 1 : 0
                    if level != self.precisionArrowLevel {
                        self.precisionArrowLevel = level; UISelectionFeedbackGenerator().selectionChanged()
                    }
                    let interval: TimeInterval
                    if horizontal {
                        interval = level == 2 ? 0.0667 : level == 1 ? 0.0855 : 0.12
                    } else {
                        interval = level == 2 ? 0.0855 : level == 1 ? 0.1429 : 0.25
                    }
                    guard elapsed >= first, self.precisionArrowCount == 1 || Date().timeIntervalSince(self.precisionArrowLast) >= interval else { return }
                    self.sendArrow(direction: direction); self.precisionArrowLast = Date(); self.precisionArrowCount += 1
                    self.showArrowHUD(direction: direction, count: self.precisionArrowCount, from: view)
                }
                precisionArrowTimer = timer; RunLoop.main.add(timer, forMode: .common)
            }
        } else if sender.state == .ended || sender.state == .cancelled || sender.state == .failed {
            // single arrow buttons:
            if let directions = (sender as? PrecisionArrowGesture)?.directions {
                if directions.count == 1 {
                    continuousButtonTimer.invalidate()
                    return
                }
            }
            precisionArrowTimer?.invalidate(); precisionArrowDirection = nil
            setArrowGlyph(nil, from: view)
            // A flick across a two-direction key's axis is ignored, not taken for a tap, even if it comes back near where it started or first crosses the threshold on release.
            let end = toolbarMotion(CGPoint(x: point.x - precisionArrowOrigin.x, y: point.y - precisionArrowOrigin.y))
            if end.arrowReady && (sender as? PrecisionArrowGesture)?.directions.contains(end.direction) != true { precisionArrowOffAxis = true }
            if sender.state == .ended && precisionArrowCount == 0 && precisionArrowOffAxis {
                dismissArrowHUD()
            } else if sender.state == .ended && precisionArrowCount == 0 && (sender as? PrecisionArrowGesture)?.tapMoves == true {
                // A key from .toolbarDefinition keeps its tap: the tap position picks the direction, as with the other arrow keys.
                dismissArrowHUD()
                let location = sender.location(in: view)
                tapPosition = CGPoint(x: location.x / view.bounds.width - 0.5, y: location.y / view.bounds.height - 0.5)
                if let item = (editorToolbar.items ?? []).first(where: { $0.toolbarView === view }) { systemAction(item) }
                if #available(iOS 17, *) { closeArrowTip(reason: .actionPerformed) }
            } else if sender.state == .ended && precisionArrowCount == 0 {
                showArrowHUD(direction: "up", count: nil, from: view); dismissArrowHUD(after: 1.4)
            } else { dismissArrowHUD() }
        }
    }

    private func showArrowTip() {
        guard #available(iOS 17, *) else { return }
        arrowTipTask?.cancel()
        let taskID = UUID()
        arrowTipTaskID = taskID
        arrowTipTask = Task { @MainActor [weak self] in
            defer {
                if self?.arrowTipTaskID == taskID {
                    self?.arrowTipTask = nil
                    self?.arrowTipTaskID = nil
                }
            }
            // toolbarTip comes first: this tip waits until toolbarTip is closed. toolbarTip never shows to a user who already has a .toolbarDefinition.
            if !ArrowToolbarTip.toolbarTipDone {
                let edited = self?.hasToolbarDefinition ?? true
                // statusUpdates may report only changes, so a status reached before this task started counts here.
                var closed = false
                switch myToolbarTip.status {
                case .invalidated: closed = true
                case .pending: break
                default: closed = edited
                }
                if !closed {
                    for await status in myToolbarTip.statusUpdates {
                        if case .invalidated = status { break }
                        // For a .toolbarDefinition user, wait only until TipKit has loaded toolbarTip: a parameter set while it loads can be lost, and this tip then never shows.
                        if edited, status != .pending { break }
                    }
                }
                guard !Task.isCancelled else { return }
                ArrowToolbarTip.toolbarTipDone = true
            }
            let tip = ArrowToolbarTip()
            for await shouldDisplay in tip.shouldDisplayUpdates {
                guard !Task.isCancelled, let self else { return }
                // Close only invalidates the tip; its popover has to be dismissed here, but not on a false that only means it was already shown.
                guard shouldDisplay else {
                    if case .invalidated = tip.status { self.arrowTipController?.dismiss(animated: true); self.arrowTipController = nil }
                    continue
                }
                // The key reaches its place only once the keyboard is up and the toolbar has finished regenerating its keys; a popover anchored earlier lands at the screen corner or on another key.
                // Right after toolbarTip closes, its popover can still be on screen and refuse this one: try again shortly.
                for _ in 0..<3 {
                    var lastFrame: CGRect?
                    for _ in 0..<50 {
                        let ready = self.arrowKeyIsPlaced && self.toolbarTipController?.viewIfLoaded?.window == nil
                        let frame = ready ? self.arrowKeyView.map { $0.convert($0.bounds, to: nil) } : nil
                        if frame != nil && frame == lastFrame { break }
                        lastFrame = frame
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    guard !Task.isCancelled else { return }
                    guard self.arrowKeyIsPlaced, let root = self.window?.rootViewController,
                          let view = self.arrowKeyView, root.presentedViewController == nil,
                          self.toolbarTipController?.viewIfLoaded?.window == nil,
                          self.arrowTipController?.presentingViewController == nil else { break }
                    let controller = TipUIPopoverViewController(tip, sourceItem: view)
                    controller.popoverPresentationController?.permittedArrowDirections = .down
                    // A touch outside the popover only dismisses it; let the first arrow flick through.
                    controller.popoverPresentationController?.passthroughViews = [self.editorToolbar]
                    root.present(controller, animated: true)
                    if controller.presentingViewController != nil {
                        self.arrowTipController = controller
                        break
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        }
    }

    private var hasToolbarDefinition: Bool {
        let definition = FileManager().urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent(".toolbarDefinition")
        return definition.map { FileManager().fileExists(atPath: $0.path) } ?? false
    }

    private var arrowKeyView: UIView? {
        (editorToolbar.items ?? []).first(where: { combinedArrowDirections[title($0) ?? ""] != nil })?.toolbarView
    }

    private var arrowKeyIsPlaced: Bool {
        guard let view = arrowKeyView, view.window != nil else { return false }
        let frame = view.convert(view.bounds, to: nil)
        return !frame.isEmpty && frame.minY > 100 && frame.maxY <= (window?.bounds.height ?? .greatestFiniteMagnitude)
    }


    func continuousButtonAction(_ button: UIBarButtonItem)  {
        if (title(button) == "up") || (title(button) == "down") || (title(button) == "up.down")
            || (title(button) == "up.down.left.right" && abs(tapPosition.x) <= abs(tapPosition.y)){
            continuousButtonTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true, block: {_ in
                self.systemAction(button)
            })
        } else if (title(button) == "left") || (title(button) == "right") || title(button) == "left.right"
                    || (title(button) == "up.down.left.right" && abs(tapPosition.x) > abs(tapPosition.y)) {
            continuousButtonTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true, block: {_ in
                self.systemAction(button)
            })
        }
    }

    private func showArrowHUD(direction: String, count: Int?, from anchor: UIView) {
        guard let window else { return }
        arrowHUDDismissal?.cancel()
        let hud: UIView
        let glass: UIVisualEffectView
        let label: UILabel
        if let existing = arrowHUD, let existingGlass = arrowHUDGlass, let existingLabel = arrowHUDLabel {
            hud = existing
            glass = existingGlass
            label = existingLabel
        } else {
            hud = UIView()
            glass = UIVisualEffectView()
            if #available(iOS 26, *) { glass.cornerConfiguration = .capsule() }
            else { glass.layer.cornerRadius = 18; glass.clipsToBounds = true }
            hud.isUserInteractionEnabled = false
            hud.accessibilityElementsHidden = true
            label = UILabel()
            label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
            label.textColor = .label
            hud.addSubview(glass)
            hud.addSubview(label)
            arrowHUD = hud
            arrowHUDGlass = glass
            arrowHUDLabel = label
        }
        let glyph = ["up": "↑", "down": "↓", "left": "←", "right": "→"][direction] ?? "↑"
        label.text = count.map { "\(glyph) ×\($0)" } ?? "Flick to move · keep holding to repeat"
        label.sizeToFit()
        let size = CGSize(width: label.bounds.width + 24, height: 36)
        let key = anchor.convert(anchor.bounds, to: window)
        hud.transform = .identity
        let anchorTop = editorToolbar.pinnedPanelTop(in: window) ?? key.minY
        hud.frame = CGRect(x: min(window.bounds.width - size.width - 8, max(8, key.midX - size.width / 2)), y: max(window.safeAreaInsets.top, anchorTop - size.height - 8), width: size.width, height: size.height)
        glass.frame = hud.bounds
        label.frame = CGRect(x: 12, y: (size.height - label.bounds.height) / 2, width: label.bounds.width, height: label.bounds.height)
        let effect: UIVisualEffect
        if let current = glass.effect { effect = current }
        else if #available(iOS 26, *) { effect = UIGlassEffect(style: .regular) }
        else { effect = UIBlurEffect(style: .systemMaterial) }
        if hud.superview == nil {
            label.alpha = 0
            if !UIAccessibility.isReduceMotionEnabled { hud.transform = CGAffineTransform(translationX: 0, y: 4) }
            window.addSubview(hud)
        }
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            glass.effect = effect
            label.alpha = 1
            hud.transform = .identity
        }
    }

    private func dismissArrowHUD(after delay: TimeInterval = 0.6) {
        arrowHUDDismissal?.cancel()
        let dismissal = DispatchWorkItem { [weak self] in
            guard let self, let hud = self.arrowHUD, let glass = self.arrowHUDGlass, let label = self.arrowHUDLabel else { return }
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                glass.effect = nil
                label.alpha = 0
                if !UIAccessibility.isReduceMotionEnabled { hud.transform = CGAffineTransform(translationX: 0, y: -4) }
            } completion: { _ in
                if glass.effect == nil { hud.removeFromSuperview() }
            }
        }
        arrowHUDDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: dismissal)
    }

    private func setArrowGlyph(_ direction: String?, from view: UIView?) {
        guard let button = (editorToolbar.items ?? []).first(where: { $0.toolbarView === view }) else { return }
        let configuration = UIDevice.current.userInterfaceIdiom == .phone ? PhoneKeyboardToolbar.symbolConfiguration : UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        // At rest the key shows its own icon again, or its text when it has no icon.
        let resting = view?.gestureRecognizers?.compactMap { $0 as? PrecisionArrowGesture }.first?.restingImage
        let image: UIImage?
        if let direction {
            guard let glyph = UIImage(systemName: "arrow." + direction, withConfiguration: configuration) else { return }
            image = glyph
        } else { image = resting?.withConfiguration(configuration) }
        button.image = image
        if let key = view as? UIButton {
            if var configuration = key.configuration {
                configuration.image = image
                configuration.title = image == nil ? button.title : nil
                if #available(iOS 26, *) {
                    configuration.symbolContentTransition = UIAccessibility.isReduceMotionEnabled ? nil : UISymbolContentTransition(.replace)
                }
                key.configuration = configuration
            } else {
                if #available(iOS 17, *), let image, !UIAccessibility.isReduceMotionEnabled {
                    key.imageView?.setSymbolImage(image, contentTransition: .replace)
                }
                key.setImage(image, for: .normal)
                key.setTitle(image == nil ? button.title : nil, for: .normal)
            }
        }
    }

    @objc func tapAction(_ sender: UITapGestureRecognizer) {
        // NSLog("tap action, sender.state: \(sender.state): \(tapPosition.x) -- \(tapPosition.y) bounds: \(sender.view!.frame.width) -- \(sender.view!.frame.height)")
        tapPosition = sender.location(in: sender.view)
        if (sender.view != nil) {
            tapPosition.x /= sender.view!.frame.width
            tapPosition.y /= sender.view!.frame.height
            tapPosition.x -= 0.5
            tapPosition.y -= 0.5
        }
        if (sender.state == .ended) {
            if !useSystemToolbar {
                for button in editorToolbar.items! {
                    if let buttonView = button.toolbarView {
                        if (buttonView == sender.view) {
                            systemAction(button)
                            return
                        }
                    }
                }
            } else {
                if let leftButtonGroups = terminalView?.inputAssistantItem.leadingBarButtonGroups {
                    for leftButtonGroup in leftButtonGroups {
                        for button in leftButtonGroup.barButtonItems {
                            if let buttonView = button.toolbarView {
                                if (buttonView == sender.view) {
                                    systemAction(button)
                                    return
                                }
                            }
                        }
                    }
                }
            }
            if let rightButtonGroups = self.terminalView?.inputAssistantItem.trailingBarButtonGroups {
                for rightButtonGroup in rightButtonGroups {
                    for button in rightButtonGroup.barButtonItems {
                        if let buttonView = button.toolbarView {
                            if (buttonView == sender.view) {
                                systemAction(button)
                                return
                            }
                        }
                    }
                }
            }
        }
    }
    
    @objc func longPressAction(_ sender: UILongPressGestureRecognizer) {
        // If up-down-left-right buttons are currently being pressed, activate multi-action arrows (instead of hide keyboard)
        
        if sender.state == .ended || (PhoneKeyboardToolbar.isCustom && (sender.state == .cancelled || sender.state == .failed)) {
            continuousButtonTimer.invalidate()
            return
        }
        #if DEBUG
        NSLog("long press action, sender.state: \(sender.state): \(tapPosition.x) -- \(tapPosition.y) bounds: \(sender.view!.frame.width) -- \(sender.view!.frame.height)")
        #endif
        if (sender.state == .began) || (sender.state == .changed) {
            tapPosition = sender.location(in: sender.view)
            if (sender.view != nil) {
                tapPosition.x /= sender.view!.frame.width
                tapPosition.y /= sender.view!.frame.height
                tapPosition.x -= 0.5
                tapPosition.y -= 0.5
            }
        }
        if (sender.state == .began) {
            // NSLog("sender of long press: \(sender)") // it's a button, now
            if !useSystemToolbar {
                for button in editorToolbar.items! {
                    // long-press == repeat action only for arrows. For anything else, it's remove keyboard.
                    if let buttonView = button.toolbarView {
                        if (buttonView == sender.view) {
                            continuousButtonAction(button)
                            return
                        }
                    }
                }
            } else {
                if let leftButtonGroups = terminalView?.inputAssistantItem.leadingBarButtonGroups {
                    for leftButtonGroup in leftButtonGroups {
                        for button in leftButtonGroup.barButtonItems {
                            if let buttonView = button.toolbarView {
                                if (buttonView == sender.view) {
                                    continuousButtonAction(button)
                                    return
                                }
                            }
                        }
                    }
                }
                if let rightButtonGroups = self.terminalView?.inputAssistantItem.trailingBarButtonGroups {
                    for rightButtonGroup in rightButtonGroups {
                        for button in rightButtonGroup.barButtonItems {
                            if let buttonView = button.toolbarView {
                                if (buttonView == sender.view) {
                                    continuousButtonAction(button)
                                    return
                                }
                            }
                        }
                    }
                }
            }
        }
        if (continuousButtonTimer.isValid) {
            return
        }
        if !PhoneKeyboardToolbar.isCustom || sender.state == .began { hideKeyboard() }
    }
    
    public lazy var emptyToolbar: UIToolbar = {
        var toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 0, height: 0))
        toolbar.tintColor = .label
        toolbar.items = []
        return toolbar
    }()
    
    // cutButton and copyButton exist, but make less sense than paste.
    // the paste command is difficult to create with long press.
    // Possible additions: undo/redo buttons
    lazy var editorToolbar: PhoneKeyboardToolbar = {
        let toolbar = PhoneKeyboardToolbar(frame: CGRect(x: 0, y: 0, width: screenWidth, height: toolbarHeight))
        toolbar.tintColor = PhoneKeyboardToolbar.isCustom ? .systemBlue : .label
        toolbar.backgroundColor = PhoneKeyboardToolbar.isCustom ? .clear : terminalBackgroundColor
        toolbar.insertSymbol = { [weak self] value, entry in
            guard let self else { return }
            // A group entry runs its own action. Without one (the swipe-down or VoiceOver period when the group
            // has no "." entry), the text is inserted.
            if let entry, let action = entry.action {
                UIApplication.shared.sendAction(action, to: entry.target, from: entry, for: nil)
                // A control entry toggles Control as the Control key does; releasing it here would switch it straight back off.
                if NSStringFromSelector(action).hasPrefix("systemAction"), self.title(entry) == "control" { return }
            } else {
                let item = UIBarButtonItem(title: value, style: .plain, target: self, action: nil)
                item.possibleTitles = ["", value]
                self.insertString(item)
            }
            DispatchQueue.main.async {
                self.releaseToolbarControl()
            }
        }
        toolbar.outsideWindow = self.window
        toolbar.symbolFontName = terminalFontName ?? factoryFontName
        toolbar.pasteTarget = self.phonePasteTarget
        toolbar.configureArrow = { [weak self] item, view in
            guard let self else { return }
            let actions = (combinedArrowDirections[self.title(item) ?? ""] ?? []).map { direction in
                UIAccessibilityCustomAction(name: direction.capitalized) { [weak self] _ in
                    self?.sendArrow(direction: direction)
                    if #available(iOS 17, *) { self?.closeArrowTip(reason: .actionPerformed) }
                    return self != nil
                }
            }
            // The two-direction keys keep their labels: "Up and down arrows", "Left and right arrows".
            if self.title(item) == "up.down.left.right" { item.accessibilityLabel = "Arrows"; view.accessibilityLabel = "Arrows" }
            item.accessibilityCustomActions = actions
            view.accessibilityCustomActions = actions
            if PhoneKeyboardToolbar.isCustom, !UIAccessibility.isVoiceOverRunning {
                self.attachPrecisionArrow(item, view: view)
            }
        }
        // Long press gesture recognizer for when the toolbar itself is pressed.
        let longPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(longPressAction(_:)))
        longPressGesture.name = "toolbar-hide"
        longPressGesture.minimumPressDuration = 1.0 // 1 second press
        longPressGesture.allowableMovement = 15 // 30 points
        longPressGesture.delegate = self
        toolbar.addGestureRecognizer(longPressGesture)
        return toolbar
    }()
    
    public func commandsArray() -> [String] {
        // re-check commands in the PATH as needed (for autocomplete and for help -l)
        var result = commandsAsArray() as! [String]
        let buf = stat.init()
        let pbuf = UnsafeMutablePointer<stat>.allocate(capacity: 1)
        pbuf.initialize(to: buf)
        // Also scan PATH for executable files:
        let executablePath = String(cString: ios_getenv("PATH"))
        // NSLog("\(executablePath)")
        for directory in executablePath.components(separatedBy: ":") {
            do {
                for file in try FileManager().contentsOfDirectory(atPath: directory) {
                    if !directory.hasPrefix(Bundle.main.resourcePath!) {
                        // We only check for exec status for files outside $APPDIR, because files inside $APPDIR cannot have the x bit set
                        // On iOS, isExecutableFile() and access() always returns false so we use stat()
                        let returnValue = stat((directory + "/" + file).utf8CString, pbuf)
                        if pbuf.pointee.st_mode & (S_IXOTH|S_IXUSR|S_IXGRP) == 0 {
                            continue
                        }
                    }
                    var newCommand = URL(fileURLWithPath: file).lastPathComponent
                    if (URL(fileURLWithPath: directory + "/" + file).isDirectory) {
                        newCommand.append("/")
                    }
                    // Do not add a command if it is already present:
                    if (!result.contains(newCommand)) {
                        result.append(newCommand)
                    }
                }
            } catch {
                // The directory is unreadable, move to next one
                continue
            }
        }
        result.sort() // make sure it's in alphabetical order
        return result
    }
    
    func applyPrompt(_ name: String) {
        let update = {
            guard self.terminalPromptName != name else { return }
            self.terminalPromptName = name
            self.refreshPrompt()
        }
        if Thread.isMainThread { update() } else { DispatchQueue.main.sync(execute: update) }
    }

    private func refreshPrompt() {
        // Never feed stdin or disturb a running command or partially typed input.
        if currentCommand.isEmpty, let view = terminalView,
           view.promptline > 0 || view.promptcolumn > 0,
           view.getLastLine().isEmpty, parsePrompt() != lastUsedPrompt {
            view.feed(text: "\r\n")
            printPrompt()
        }
    }

    func parsePrompt() -> String {
        if terminalPromptName != "custom" {
            let directory = currentDirectory.isEmpty ? FileManager.default.currentDirectoryPath : currentDirectory
            let path = String(cString: ios_getBookmarkedVersion(directory.utf8CString))
            if let prompt = TerminalPrompts.render(terminalPromptName, path: path, colored: terminalTheme != nil) { return prompt }
        }
        // Documentation from: https://www.cyberciti.biz/tips/howto-linux-unix-bash-shell-setup-prompt.html
        // Not implemented: \nnn (octal char), \[ \] (non-printing characters)
        // - get PS1 from environment:
        guard let promptC = getenv("PS1") else {
            return "$ "
        }
        guard let prompt = String(utf8String: promptC) else {
            return "$ "
        }
        // - parse PS1 (bash syntax) using a regexp:
        do {
            let regex = try NSRegularExpression(pattern: #"\\[]adDehHjlnrstT@AuvVwW!#$\[0-7]"#, options: [])
            let matches = regex.matches(in: prompt, range: NSRange(prompt.startIndex..<prompt.endIndex, in: prompt))
            var offset = 0
            var newPrompt = ""
            for match in matches {
                var range = match.range
                newPrompt += prompt[prompt.index(prompt.startIndex, offsetBy:offset)..<prompt.index(prompt.startIndex, offsetBy: range.lowerBound)]
                let subString = prompt[prompt.index(prompt.startIndex, offsetBy:range.lowerBound)..<prompt.index(prompt.startIndex, offsetBy: range.upperBound)]
                // NSLog("Found: \(subString)")
                if (subString.first != "\\") {
                    // This should never happen, but let's keep it
                    newPrompt += subString
                } else {
                    // It starts with "\", get the second element:
                    let n = subString.index(subString.startIndex, offsetBy:1)
                    let matchingElement = subString[n]
                    // match on the second element:
                    switch (matchingElement) {
                        //aAdDehHjlnrstTuvVwW@! # $ [0-7]
                    case "a": // ASCII bell character (07)
                        newPrompt += "\u{0007}"
                    case "A": // current time in 24-hour HH:MM format
                        let format = DateFormatter()
                        format.dateFormat = "HH:mm"
                        newPrompt += format.string(from: Date())
                    case "d": // the date in “Weekday Month Date” format (e.g., “Tue May 26”)
                        let format = DateFormatter()
                        format.dateFormat = "E MMM d"
                        newPrompt += format.string(from: Date())
                    case "D": // \D{format} : the format is passed to strftime(3) and the result is inserted into the prompt string; an empty format results in a locale-specific time representation. The braces are required
                        var formatStringParse = prompt[prompt.index(prompt.startIndex, offsetBy:range.upperBound)..<prompt.endIndex]
                        if (formatStringParse.hasPrefix("{")) {
                            formatStringParse.removeFirst()
                            if let formatString = formatStringParse.split(separator: "}").first {
                                let maxSize: UInt = 256
                                var buffer: [CChar] = [CChar](repeating: 0, count: Int(maxSize))
                                var time: time_t = Int(NSDate().timeIntervalSince1970)
                                _ = strftime(&buffer, Int(maxSize), String(formatString).toCString(), localtime(&time))
                                newPrompt += String(cString: buffer)
                                // Advance to after "}":
                                range = NSRange(prompt.range(of: "}", options: [], range: (prompt.index(prompt.startIndex, offsetBy:range.upperBound)..<prompt.endIndex))!, in: prompt)
                            }
                        }
                    case "e": // escape character
                        newPrompt += escape
                        // hHjlnrstTuvVwW@! # $
                    case "h", "H": // the hostname up to the first ‘.’ or the hostname
                        // No easy access to hostname, we print the device name:
                        newPrompt += UIDevice.current.name
                    case "j": // the number of jobs currently managed by the shell
                        newPrompt += "0" // no job management
                    case "l": // the basename of the shell's terminal device name
                        newPrompt += UIDevice.current.localizedModel
                    case "n", "r": // newline, carriage return
                        newPrompt += subString
                    case "s": // the name of the shell, the basename of $0 (the portion following the final slash)
                        if let appName = Bundle.main.infoDictionary?["CFBundleName"] as? String {
                            newPrompt += appName
                        } else {
                            newPrompt += "a-Shell"
                        }
                    case "t": // the current time in 24-hour HH:MM:SS format
                        let format = DateFormatter()
                        format.dateFormat = "HH:mm:ss"
                        newPrompt += format.string(from: Date())
                    case "T": // the current time in 12-hour HH:MM:SS format
                        let format = DateFormatter()
                        format.dateFormat = "h:mm:ss"
                        newPrompt += format.string(from: Date())
                    case "u": // username
                        if let username = ios_getenv("USERNAME") {
                            newPrompt += String(utf8String: username) ?? "mobile"
                            break;
                        }
                        if let username = ios_getenv("USER") {
                            newPrompt += String(utf8String: username) ?? "mobile"
                            break;
                        }
                        if let username = ios_getenv("LOGNAME") {
                            newPrompt += String(utf8String: username) ?? "mobile"
                            break;
                        }
                        if let pw = getpwuid((getuid())) {
                            if let username = pw.pointee.pw_name {
                                newPrompt += String(utf8String: username) ?? "mobile"
                                break;
                            }
                        }
                        newPrompt += "mobile"
                    case "v": //  the version of bash (e.g., 2.00)
                        if let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                            newPrompt += currentVersion
                        }
                    case "V": // the release of bash, version + patch level (e.g., 2.00.0)
                        if let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                            newPrompt += currentVersion
                            if let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
                                newPrompt += " " + currentBuild
                            }
                        }
                    case "w": // the current working directory, with $HOME abbreviated with a tilde
                        let currentDirectory = FileManager().currentDirectoryPath
                        let path = String(cString: ios_getBookmarkedVersion(currentDirectory.utf8CString))
                        newPrompt += path
                    case "W": // the basename of the current working directory, with $HOME abbreviated with a tilde
                        let currentDirectory = FileManager().currentDirectoryPath
                        let path = String(cString: ios_getBookmarkedVersion(currentDirectory.utf8CString))
                        let pathComponents = path.split(separator: "/")
                        if (pathComponents.count > 1) {
                            newPrompt += pathComponents[pathComponents.endIndex - 1]
                        } else {
                            newPrompt += path
                        }
                    case "@": // the current time in 12-hour am/pm format
                        let format = DateFormatter()
                        format.dateFormat = "h:mm a"
                        newPrompt += format.string(from: Date())
                    case "!", "#": //  the history number of this command or the command number of this command
                        newPrompt += String(history.count)
                    case "$": // if the effective UID is 0, a #, otherwise a $
                        newPrompt += "$"
                    case "[", "]": // supposed to encase zero-length characters. Not needed for a-Shell.
                        break
                    case "0", "1", "2", "3", "4", "5", "6", "7": // \nnn: unicode character in octal
                        let code = prompt[prompt.index(prompt.startIndex, offsetBy:range.lowerBound + 1)..<prompt.index(prompt.startIndex, offsetBy: range.upperBound + 2)]
                        if let unicodeScalar = UInt8(code, radix: 8) {
                            newPrompt += String(Character(UnicodeScalar(unicodeScalar)))
                        } else {
                            // conversion failure, store the unmodified string:
                            newPrompt += "\\" + code
                        }
                        let newRange = prompt.index(prompt.startIndex, offsetBy:range.lowerBound)..<prompt.index(prompt.startIndex, offsetBy: range.upperBound+2)
                        range = NSRange(newRange, in: prompt)
                    default:
                        newPrompt += subString
                    }
                }
                offset = range.upperBound
                // NSLog("Edited prompt: \(newPrompt) offset: \(offset)")
            }
            newPrompt += prompt[prompt.index(prompt.startIndex, offsetBy:offset)..<prompt.index(prompt.endIndex, offsetBy: 0)]
            return newPrompt
        }
        catch {
            NSLog("Failed regexp creation")
        }
        return "$ "
    }
    
    func printPrompt() {
        guard terminalView != nil else { return }
        if (self.currentCommand == "") {
            lastUsedPrompt = parsePrompt()
            DispatchQueue.main.async {
                // Editors may reset DECSCUSR to a block; the prompt uses the user's configured cursor.
                let cursorShape = self.terminalCursorShape ?? factoryCursorShape
                self.terminalView!.setCursorStyle(shape: cursorShape.lowercased())
                // reset mouse mode to .off, so we can scroll:
                // before the prompt, so it can be overridden by the prompt.
                self.terminalView!.feed(text: self.escape + "[?1000l")
                // also let's get out of bracketed paste mode:
                self.terminalView!.feed(text: self.escape + "[?2004l")
                // again, the user can override this in the prompt.
                // Now print the prompt:
                self.terminalView!.ensureCaretIsVisible()
                self.terminalView!.feed(text: self.lastUsedPrompt)
                self.terminalView!.setPromptEnd()
            }
        } else {
            if let data = "\n".data(using: .utf8) {
                stdin_file_input?.write(data)
            }
        }
    }
    
    func printHistory() {
        for command in history {
            fputs(command + "\n", thread_stdout)
        }
    }
    
    func printText(string: String) {
        fputs(string, thread_stdout)
    }
    
    func printError(string: String) {
        fputs(string, thread_stderr)
    }
    
    @objc func closeWindow() {
        // Only close if all running functions are terminated:
        NSLog("Closing window: \(currentCommand)")
        if (currentCommand != "") {
            // There is a command running. Wait.
            // TODO: trigger cleanup depending on command (exit for nslookup, for ex.)
            closeAfterCommandTerminates = true
            return
        }
        let deviceModel = UIDevice.current.model
        if (deviceModel.hasPrefix("iPad")) {
            // This call doesn't do anything on iPhones
            UIApplication.shared.requestSceneSessionDestruction(self.windowScene!.session, options: nil)
        }
    }
    
    func clearScreen() {
        // Reset terminal: ^[c
        let clear = {
            self.terminalView?.feed(text: self.escape + "c")
            self.windowPrintedContent = "";
        }
        if Thread.isMainThread { clear() } else { DispatchQueue.main.async(execute: clear) }
    }
    
    func executeWebAssembly(arguments: [String]?) -> Int32 {
        guard (arguments != nil) else { return -1 }
        guard (arguments!.count >= 2) else { return -1 } // There must be at least one command
        let commandNumber = Int(webAssemblyCommandOrder() - 1)
        NSLog("WebAssembly command position: \(commandNumber)")
        while (commandsStack.count <= commandNumber) {
            commandsStack.append(nil)
        }
        while (resultStack.count <= commandNumber) {
            resultStack.append(nil)
        }
        // copy arguments:
        let command = arguments![1]
        var argumentString = "["
        for c in 1...arguments!.count-1 {
            if let argument = arguments?[c] {
                // replace quotes and backslashes in arguments:
                let sanitizedArgument = argument.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                argumentString = argumentString + " \"" +  sanitizedArgument + "\","
            }
        }
        argumentString = argumentString + "]"
        NSLog("Entered webAssemblyCommand: \(argumentString) at position: \(commandNumber) = \(commandsStack.count) results: \(resultStack.count)")
        // async functions don't work in WKWebView (so, no fetch, no WebAssembly.instantiateStreaming)
        // Instead, we load the file in swift and send the base64 version to JS
        let currentDirectory = FileManager().currentDirectoryPath
        let fileName = command.hasPrefix("/") ? command : currentDirectory + "/" + command
        guard let buffer = NSData(contentsOf: URL(fileURLWithPath: fileName)) else {
            fputs("wasm: file \(command) not found\n", thread_stderr)
            finishedPreparingWebAssemblyCommand();
            return -1
        }
        var environmentAsJSDictionary = "{"
        if let localEnvironment = environmentAsArray() {
            for variable in localEnvironment {
                if let envVar = variable as? String {
                    // Let's not carry environment variables with quotes:
                    if (envVar.contains("\"")) {
                        continue
                    }
                    let components = envVar.components(separatedBy:"=")
                    if (components.count <= 1) {
                        continue
                    }
                    let name = components[0]
                    var value = envVar
                    if (value.count > name.count + 1) {
                        value.removeFirst(name.count + 1)
                    } else {
                        continue
                    }
                    value = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
                    // NSLog("envVar: \(envVar) name: \(name) value: \(value)")
                    environmentAsJSDictionary += "\"" + name + "\"" + ":" + "\"" + value + "\",\n"
                }
            }
        }
        environmentAsJSDictionary += "}"
        let base64string = buffer.base64EncodedString()
        let javascript = "executeWebAssembly(\"\(base64string)\", " + argumentString + ", \"" + currentDirectory + "\", \(ios_isatty(STDIN_FILENO)), " + environmentAsJSDictionary + ");"
        
        var webAssemblyCommand = javascriptCommand()
        webAssemblyCommand.jsCommand = javascript
        webAssemblyCommand.thread_stdin_copy = thread_stdin
        webAssemblyCommand.thread_stdout_copy = thread_stdout
        webAssemblyCommand.thread_stderr_copy = thread_stderr
        webAssemblyCommand.webAssemblyGroup = DispatchGroup()
        webAssemblyCommand.originalCommand = argumentString
        webAssemblyCommand.workingDirectory = currentDirectory
        webAssemblyCommand.stdout_fileName = ""
        webAssemblyCommand.stderr_fileName = ""

        var stdoutFilePathCString = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        _ = fcntl(fileno(thread_stdout), F_GETPATH, &stdoutFilePathCString)
        let stdoutFilePath = String(cString: stdoutFilePathCString)
        var stderrFilePathCString = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        _ = fcntl(fileno(thread_stderr), F_GETPATH, &stderrFilePathCString)
        let stderrFilePath = String(cString: stderrFilePathCString)
        let stdoutDirectOutput = (fileno(thread_stdout) == fileno(stdout_file))
        let stderrDirectOutput = (fileno(thread_stderr) == fileno(stdout_file))
        
        NSLog("Created webAssemblyCommand: \(argumentString) at position: \(commandNumber) stdout:\(fileno(thread_stdout)) stdout command: \(fileno(stdout_file))")
        if (stdoutFilePath.count == 0) && !stdoutDirectOutput {
            webAssemblyCommand.stdout_fileName = NSTemporaryDirectory() + "wasm_command_\(commandNumber).out"
            NSLog("We redirect the standard output to a file: \(webAssemblyCommand.stdout_fileName)")
        }
        if (stderrFilePath.count == 0) && !stderrDirectOutput && (fileno(thread_stderr) != fileno(thread_stdout)) {
            webAssemblyCommand.stderr_fileName = NSTemporaryDirectory() + "wasm_command_\(commandNumber).err"
            NSLog("We redirect the standard error to a different file: \(webAssemblyCommand.stderr_fileName)")
        }

        if (commandsStack[commandNumber] == nil) {
            commandsStack[commandNumber] = webAssemblyCommand
            resultStack[commandNumber] = nil
        } else {
            NSLog("webAssemblyCommand collision detected!")
            commandsStack.append(webAssemblyCommand)
            resultStack.append(nil)
        }
        // This is the key issue for pipes in dash: make sure the resultStack and commandStack are in sync
        // Also need to test (again) that this works in a-Shell shell.
        finishedPreparingWebAssemblyCommand();
        // Don't start the command, don't return from the command.
        webAssemblyCommand.webAssemblyGroup?.enter()
        webAssemblyCommand.webAssemblyGroup?.wait()
        
        // The command borrows its caller's streams; leave their cleanup to the caller.
        
        // if resultStack[commandNumber] does not exist, something went wrong.
        // Don't crash, but raise the issue.
        return (resultStack[commandNumber] ?? -1)
    }
    
    func endWebAssemblyCommand(error: Int32, message: String) {
        if executeWebAssemblyCommandsRunning && webAssemblyTimer.isValid {
            discardWebAssemblyChildren()
            errorCode = error
            errorMessage = message
            currentDispatchGroup?.leave()
            webAssemblyTimer.invalidate()
        }
    }
    
    func copyOutputFile(_ path: String, toDescriptor descriptor: Int32, group: DispatchGroup) {
        group.enter()
        DispatchQueue.global().async {
            defer {
                try? FileManager().removeItem(atPath: path)
                group.leave()
            }
            do {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                    let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
                    try output.write(contentsOf: data)
                }
            }
            catch {
                NSLog("Something went wrong in writing the data from \(path) to \(descriptor): \(error).")
            }
        }
    }

    func executeWebAssemblyCommands() {
        // since we're multi-threaded, we could be executing this while executeWebAssembly() is still running. So we wait.
        // NSLog("executeWebAssemblyCommands: url: \(webView?.url)")
        var wasmEndedWithError = false;
        NSLog("Starting executeWebAssemblyCommands, commands: \(commandsStack.count) results: \(resultStack.count) = \(resultStack) executeWebAssemblyCommandsRunning= \(executeWebAssemblyCommandsRunning)")
        if (commandsStack.isEmpty) {
            NSLog("executeWebAssemblyCommands: empty stack")
            return
        }
        if (executeWebAssemblyCommandsRunning) {
            // Only run one of these at a time
            return
        }
        executeWebAssemblyCommandsRunning = true
        while let command = commandsStack.popLast() {
            if (command == nil) {
                continue
            }
            let position = commandsStack.count
            javascriptRunning = true
            let javascriptGroup = DispatchGroup()
            javascriptGroup.enter()
            currentDispatchGroup = javascriptGroup;
            DispatchQueue.main.async {
                // Check the webassembly interpreter regularly (required in iOS 18 and above, a good idea nevertheless)
                // See https://discord.com/channels/935519150305050644/935519150305050647/1431680783122174205
                self.webAssemblyTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { timer in
                    self.webView?.evaluateJavaScript("commandIsRunning;") { (result, error) in
                        // A queued callback can arrive after the next guest starts.
                        guard self.webAssemblyTimer === timer, timer.isValid else { return }
                        if let error = error {
                            print(error)
                            wasmEndedWithError = true
                            self.endWebAssemblyCommand(error: -1, message: "The WebAssembly interpreter is not running (either crashed or not yet started).")
                        }
                        if let result = result as? Bool {
                            if (!result) {
                                self.endWebAssemblyCommand(error: 0, message: "")
                            }
                        }
                    }
                }
                self.webAssemblyProcessDirectory = command!.workingDirectory
                self.thread_stdin_copy = command!.thread_stdin_copy
                if (command!.stdout_fileName == "") {
                    self.thread_stdout_copy = command!.thread_stdout_copy
                } else {
                    self.thread_stdout_copy = fopen(command!.stdout_fileName, "w")
                    if (fileno(command!.thread_stdout_copy) == fileno(command!.thread_stderr_copy)) {
                        self.thread_stderr_copy = self.thread_stdout_copy
                    }
                }
                if (command!.stderr_fileName == "") {
                    self.thread_stderr_copy = command!.thread_stderr_copy
                } else {
                    self.thread_stderr_copy = fopen(command!.stderr_fileName, "w")
                }
                self.stdinString = "" // reinitialize stdin
                NSLog("Executing \(command!.originalCommand) in executeWebAssComm, position= \(self.commandsStack.count) stdin: \(fileno(self.thread_stdin_copy)) stdout: \(fileno(self.thread_stdout_copy)) stderr: \(fileno(self.thread_stderr_copy)) ")
                self.webView?.evaluateJavaScript(command!.jsCommand)
                // javascriptGroup.leave() // This is now triggered by a prompt() call
            }
            // force synchronization:
            javascriptGroup.wait()
            resultStack[position] = errorCode
            if (errorMessage.count > 0) {
                wasmEndedWithError = true
                // webAssembly compile error:
                if (thread_stderr_copy != nil) {
                    NSLog("Wasm error: \(errorMessage)")
                    fputs(errorMessage + "\n", thread_stderr_copy);
                }
            }
            javascriptRunning = false
            
            if (thread_stdin_copy == nil) {
                // Strangely, the letters typed after ^D do not appear on screen. We force two carriage return to get the prompt visible:
                terminalView?.feed(text: "\n\n")
            }
            // The next command in the queue may be the reader of this output: copy it from a
            // background thread, and release the caller (which closes its streams) once it is written.
            let copies = DispatchGroup()
            if (command!.stdout_fileName != "") {
                fflush(thread_stdout_copy)
                fclose(thread_stdout_copy)
                copyOutputFile(command!.stdout_fileName, toDescriptor: fileno(command!.thread_stdout_copy), group: copies)
            }
            if (command!.stderr_fileName != "") {
                fflush(thread_stderr_copy)
                fclose(thread_stderr_copy)
                copyOutputFile(command!.stderr_fileName, toDescriptor: fileno(command!.thread_stderr_copy), group: copies)
            }
            // Do not close thread_stdin because if it's a pipe, processes could still be writing into it
            // fclose(thread_stdin)
            // Wait until the command is done, signal is sent by prompt()
            let commandGroup = command!.webAssemblyGroup
            copies.notify(queue: DispatchQueue.global()) {
                commandGroup?.leave()
            }
        }
        NSLog("Ended executeWebAssemblyCommands, commands: \(commandsStack.count) results: \(resultStack.count) = \(resultStack)")
        
        executeWebAssemblyCommandsRunning = false
        // Restart the webAssembly engine after an error:
        if (wasmEndedWithError) {
            DispatchQueue.main.async {
                NSLog("reloaded webView after an error")
                // Note: reload is not enough, I need to clear the JS state.
                self.webView?.reloadFromOrigin()
            }
        }
    }
    
    func printJscUsage() {
        fputs("Usage: jsc file.js [--in-window] [--silent] [arguments]\n       jsc --reset\nExecutes JavaScript file.js.\n--in-window: runs inside the main window (can change terminal appearance or behaviour; use with caution).\n--silent: do not print the result of the JavaScript execution.\nOther arguments are passed to the command through process.argv.\njsc --reset: forces a restart of the JavaScript engine.\n", thread_stdout)
    }
    
    func executeJavascript(arguments: [String]?) {
        guard (arguments != nil) else {
            printJscUsage()
            return
        }
        guard (arguments!.count > 1) else {
            printJscUsage()
            return
        }
        let command = arguments![1]
        if (command == "--reset") {
            DispatchQueue.main.async {
                NSLog("reloading webView (on purpose)")
                self.webView?.reloadFromOrigin()
            }
            return
        }
        if ((command == "--help") || (command == "-h")) {
            printJscUsage()
            return
        }
        var silent = false
        var jscWebView = webView
        var process_args = "var process = process ?? {}; process.argv = [";
        for argument in arguments! {
            if (argument == "--in-window") {
                fputs("--in-window is not supported anymore.", thread_stderr)
            } else if ((argument == "--silent") && !silent) {
                silent = true
            } else {
                process_args += "'" + argument + "', ";
            }
        }
        process_args += "];"
        // Also add the environment to the process variable:
        process_args += "process.env = {";
        if let localEnvironment = environmentAsArray() {
            for variable in localEnvironment {
                if let envVar = variable as? String {
                    // Let's not carry environment variables with quotes:
                    if (envVar.contains("\"")) {
                        continue
                    }
                    let components = envVar.components(separatedBy:"=")
                    if (components.count <= 1) {
                        continue
                    }
                    let name = components[0]
                    var value = envVar
                    if (value.count > name.count + 1) {
                        value.removeFirst(name.count + 1)
                    } else {
                        continue
                    }
                    value = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
                    // NSLog("envVar: \(envVar) name: \(name) value: \(value)")
                    process_args += "\"" + name + "\"" + ":" + "\"" + value + "\",\n"
                }
            }
        }
        process_args += "};"
        let currentDirectory = FileManager().currentDirectoryPath
        // let fileName = FileManager().currentDirectoryPath + "/" + command
        NSLog("filename: \(command)")
        let fileName = command.hasPrefix("/") ? command : currentDirectory + "/" + command
        thread_stdin_copy = thread_stdin
        thread_stdout_copy = thread_stdout
        thread_stderr_copy = thread_stderr
        if (javascriptRunning) {
            fputs("We can't execute JavaScript from a script already running JavaScript.", thread_stderr)
            return
        }
        javascriptRunning = true
        do {
            var fileContent = try String(contentsOf: URL(fileURLWithPath: fileName), encoding: String.Encoding.utf8)
            if (fileContent.hasPrefix("#!")) {
                // shebang for javascript, must remove before execution
                if (fileContent.contains("\n")) {
                    if let index = fileContent.firstIndex(of: "\n") {
                        fileContent = String(fileContent.suffix(from: index))
                    }
                }
            }
            // process.args only available in webView
            var javascript = fileContent
            if (jscWebView == webView) {
                javascript = process_args + fileContent
            }
            if #available(iOS 15.0, *), false {
                // Execution of asynchronous JS code, while still waiting for the result
                // Note: this code has been deactivated. Try to find out why, possibly reactivate.
                Task { @MainActor in
                    do {
                        let result = try await jscWebView?.callAsyncJavaScript(javascript, arguments: [:], in: nil, contentWorld: .page)
                        if (!silent) {
                            if let result = result {
                                if let string = result as? String {
                                    fputs(string, thread_stdout_copy)
                                    fputs("\n", thread_stdout_copy)
                                }  else if let number = result as? Int32 {
                                    fputs("\(number)", thread_stdout_copy)
                                    fputs("\n", thread_stdout_copy)
                                } else if let number = result as? Float {
                                    fputs("\(number)", thread_stdout_copy)
                                    fputs("\n", thread_stdout_copy)
                                } else {
                                    fputs("\(result)", thread_stdout_copy)
                                    fputs("\n", thread_stdout_copy)
                                }
                                fflush(thread_stdout_copy)
                                fflush(thread_stderr_copy)
                            }
                        }
                        javascriptRunning = false
                    }
                    catch {
                        // Extract information about *where* the error is, etc.
                        NSLog("Error in JSC: \(error)")
                        let userInfo = (error as NSError).userInfo
                        fputs("jsc: Error ", thread_stderr_copy)
                        // WKJavaScriptExceptionSourceURL is wasm.html, of course.
                        fputs("in file " + command + " ", thread_stderr_copy)
                        if let line = userInfo["WKJavaScriptExceptionLineNumber"] as? Int32 {
                            fputs("at line \(line)", thread_stderr_copy)
                        }
                        if let column = userInfo["WKJavaScriptExceptionColumnNumber"] as? Int32 {
                            fputs(", column \(column): ", thread_stderr_copy)
                        } else {
                            fputs(": ", thread_stderr_copy)
                        }
                        if let message = userInfo["WKJavaScriptExceptionMessage"] as? String {
                            fputs(message + "\n", thread_stderr_copy)
                        } else if let message = userInfo["NSLocalizedDescription"] as? String {
                            fputs(message + "\n", thread_stderr_copy)
                        }
                        fflush(thread_stderr_copy)
                        javascriptRunning = false
                    }
                }
            } else {
                // before iOS 15: execute JS code synchronously. Will give an error an async JS code.
                DispatchQueue.main.async {
                    jscWebView?.evaluateJavaScript(javascript) { (result, error) in
                        if let error = error {
                            // Extract information about *where* the error is, etc.
                            NSLog("Error in JSC: \(error)")
                            let userInfo = (error as NSError).userInfo
                            fputs("jsc: Error ", self.thread_stderr_copy)
                            // WKJavaScriptExceptionSourceURL is wasm.html, of course.
                            fputs("in file " + command + " ", self.thread_stderr_copy)
                            if let line = userInfo["WKJavaScriptExceptionLineNumber"] as? Int32 {
                                fputs("at line \(line)", self.thread_stderr_copy)
                            }
                            if let column = userInfo["WKJavaScriptExceptionColumnNumber"] as? Int32 {
                                fputs(", column \(column): ", self.thread_stderr_copy)
                            } else {
                                fputs(": ", self.thread_stderr_copy)
                            }
                            if let message = userInfo["WKJavaScriptExceptionMessage"] as? String {
                                fputs(message + "\n", self.thread_stderr_copy)
                            } else if let message = userInfo["NSLocalizedDescription"] as? String {
                                fputs(message + "\n", self.thread_stderr_copy)
                            }
                            fflush(self.thread_stderr_copy)
                        }
                        if (!silent) {
                            if let result = result {
                                if let string = result as? String {
                                    fputs(string, self.thread_stdout_copy)
                                    fputs("\n", self.thread_stdout_copy)
                                }  else if let number = result as? Int32 {
                                    fputs("\(number)", self.thread_stdout_copy)
                                    fputs("\n", self.thread_stdout_copy)
                                } else if let number = result as? Float {
                                    fputs("\(number)", self.thread_stdout_copy)
                                    fputs("\n", self.thread_stdout_copy)
                                } else {
                                    fputs("\(result)", self.thread_stdout_copy)
                                    fputs("\n", self.thread_stdout_copy)
                                }
                                fflush(self.thread_stdout_copy)
                                fflush(self.thread_stderr_copy)
                            }
                        }
                        self.javascriptRunning = false
                    }
                }
            }
        }
        catch {
            fputs("Error executing JavaScript file: " + command + ": \(error) \n", thread_stderr)
            javascriptRunning = false
        }
        while (javascriptRunning) {
            if (thread_stdout != nil && stdout_active) { fflush(thread_stdout) }
            if (thread_stderr != nil && stdout_active) { fflush(thread_stderr) }
        }
        thread_stdin_copy = nil
        thread_stdout_copy = nil
        thread_stderr_copy = nil
    }
    
    // display the current configuration of the window.
    func showConfigWindow() {
        fputs("prompt: \(terminalPromptName)\n", thread_stdout)
        fputs("theme: \(terminalThemeName.isEmpty ? "system" : terminalThemeName)\n", thread_stdout)
        if let theme = terminalTheme {
            fputs("ANSI: " + theme.colors.dropFirst(3).map { $0.uppercased() }.joined(separator: " ") + "\n", thread_stdout)
        }
        if (terminalFontName != nil) {
            fputs(terminalFontName! + " ", thread_stdout)
        } else {
            fputs(factoryFontName + " ", thread_stdout)
        }
        if (terminalFontSize != nil) {
            fputs("\(terminalFontSize!) pt, ", thread_stdout)
        } else {
            fputs("\(factoryFontSize) pt, ", thread_stdout)
        }
        if (terminalBackgroundColor == nil) {
            fputs(" background: system ", thread_stdout)
        } else if (terminalBackgroundColor == .systemBackground) {
            fputs(" background: system ", thread_stdout)
        } else {
            var r:CGFloat = 0
            var g:CGFloat = 0
            var b:CGFloat = 0
            var a:CGFloat = 0
            terminalBackgroundColor!.getRed(&r, green: &g, blue: &b, alpha: &a)
            fputs(String(format: "background: %.2f %.2f %.2f ", r, g, b), thread_stdout)
        }
        if (terminalForegroundColor == nil) {
            fputs(" foreground: system ", thread_stdout)
        } else if (terminalForegroundColor == .placeholderText) {
            fputs(" foreground: system ", thread_stdout)
        } else {
            var r:CGFloat = 0
            var g:CGFloat = 0
            var b:CGFloat = 0
            var a:CGFloat = 0
            terminalForegroundColor!.getRed(&r, green: &g, blue: &b, alpha: &a)
            fputs(String(format: "foreground: %.2f %.2f %.2f ", r, g, b), thread_stdout)
        }
        if (terminalCursorColor == nil) {
            fputs(" cursor: system ", thread_stdout)
        } else if (terminalCursorColor == .link) {
            fputs(" cursor: system ", thread_stdout)
        } else {
            var r:CGFloat = 0
            var g:CGFloat = 0
            var b:CGFloat = 0
            var a:CGFloat = 0
            terminalCursorColor!.getRed(&r, green: &g, blue: &b, alpha: &a)
            fputs(String(format: "cursor: %.2f %.2f %.2f ", r, g, b), thread_stdout)
        }
        if (terminalCursorShape == nil) {
            fputs(factoryCursorShape.lowercased(), thread_stdout)
        } else {
            fputs(terminalCursorShape?.lowercased(), thread_stdout)
        }
        if (terminalFontLigature == nil) {
            fputs(" ligatures: " + factoryFontLigature, thread_stdout)
        } else {
            fputs(" ligatures: " + terminalFontLigature!, thread_stdout)
        }
        fputs("\n", thread_stdout)
    }
    
    func applyTheme(_ theme: TerminalTheme?, name: String) {
        let update = {
            self.terminalThemeName = name
            self.terminalTheme = theme
            self.terminalBackgroundColor = theme.map { UIColor(hexString: $0.colors[0]) }
            self.terminalForegroundColor = theme.map { UIColor(hexString: $0.colors[1]) }
            self.terminalCursorColor = theme.map { UIColor(hexString: $0.colors[2]) }
            self.writeConfigWindow()
        }
        if Thread.isMainThread { update() } else { DispatchQueue.main.sync(execute: update) }
    }

    func themeColorOverrides() -> (background: UIColor?, foreground: UIColor?, cursor: UIColor?) {
        guard let theme = terminalTheme else {
            return (terminalBackgroundColor, terminalForegroundColor, terminalCursorColor)
        }
        return (
            terminalBackgroundColor?.toHexString() == UIColor(hexString: theme.colors[0]).toHexString() ? nil : terminalBackgroundColor,
            terminalForegroundColor?.toHexString() == UIColor(hexString: theme.colors[1]).toHexString() ? nil : terminalForegroundColor,
            terminalCursorColor?.toHexString() == UIColor(hexString: theme.colors[2]).toHexString() ? nil : terminalCursorColor
        )
    }

    func restoreTheme(_ name: String?) {
        do {
            let theme = try name.map { try TerminalThemes.load($0) }
            terminalThemeName = name ?? ""
            terminalTheme = theme
            terminalBackgroundColor = theme.map { UIColor(hexString: $0.colors[0]) }
            terminalForegroundColor = theme.map { UIColor(hexString: $0.colors[1]) }
            terminalCursorColor = theme.map { UIColor(hexString: $0.colors[2]) }
        } catch {
            terminalThemeName = ""
            terminalTheme = nil
            terminalBackgroundColor = (UserDefaults.standard.string(forKey: "backgroundColor")).map { UIColor(hexString: $0) }
            terminalForegroundColor = (UserDefaults.standard.string(forKey: "foregroundColor")).map { UIColor(hexString: $0) }
            terminalCursorColor = (UserDefaults.standard.string(forKey: "cursorColor")).map { UIColor(hexString: $0) }
            terminalView?.feed(text: "Theme \(name ?? ""): \(error.localizedDescription) Using stored or system colors.\r\n")
        }
    }

    func writeConfigWindow() {
        // Force rewrite of all color parameters. Used for reset.
        let traitCollection = window?.windowScene?.traitCollection ?? terminalView!.traitCollection
        // Set scene parameters (unless they were set before)
        let backgroundColor = terminalBackgroundColor ?? UIColor.systemBackground.resolvedColor(with: traitCollection)
        let foregroundColor = terminalForegroundColor ?? UIColor.placeholderText.resolvedColor(with: traitCollection)
        let cursorColor = terminalCursorColor ?? UIColor.link.resolvedColor(with: traitCollection)
        // TODO: add font size and font name
        let fontSize = terminalFontSize ?? factoryFontSize
        let fontName = terminalFontName ?? factoryFontName
        let cursorShape = terminalCursorShape ?? factoryCursorShape
        let fontLigature = terminalFontLigature ?? factoryFontLigature
        DispatchQueue.main.async {  // SwiftTerm changes to the UI must happen on the main thread
            // Force writing all config to term. Used when we changed many parameters.
            self.terminalView?.installColors(self.terminalTheme?.colors.dropFirst(3).map { UIColor(hexString: $0).toSwiftTermColor() } ?? SwiftTerm.Color.defaultInstalledColors)
            self.terminalView?.backgroundColor = backgroundColor
            self.terminalView?.inputAccessoryView?.backgroundColor = PhoneKeyboardToolbar.isCustom ? .clear : self.terminalBackgroundColor
            self.window?.rootViewController?.view.backgroundColor = self.terminalBackgroundColor ?? .systemBackground
            self.terminalView?.nativeBackgroundColor = backgroundColor
            self.setEnvironmentFGBG(foregroundColor: foregroundColor, backgroundColor: backgroundColor)
            self.terminalView?.getTerminal().backgroundColor = (backgroundColor.toSwiftTermColor())
            self.terminalView?.tintColor = foregroundColor
            self.terminalView?.nativeForegroundColor = foregroundColor
            self.terminalView?.getTerminal().foregroundColor = (foregroundColor.toSwiftTermColor())
            self.terminalView?.caretColor = cursorColor
            self.terminalView?.getTerminal().cursorColor = (cursorColor.toSwiftTermColor())
            self.terminalView?.selectedTextBackgroundColor = cursorColor.makeTransparent()
            self.editorToolbar.symbolFontName = fontName
            if let terminalFont = TerminalFonts.font(named: fontName, size: CGFloat(fontSize)) ?? UIFont(name: factoryFontName, size: CGFloat(fontSize)) {
                self.terminalView?.font = terminalFont
                self.basicCharWidth = NSAttributedString(string: "m", attributes: [.font: terminalFont]).size().width
            }
            self.terminalView?.setCursorStyle(shape: cursorShape.lowercased())
            NotificationCenter.default.post(name: .init("terminalThemeChanged"), object: self.terminalView)
        }
    }
    
    func configWindow(fontSize: Float?, fontName: String?, backgroundColor: UIColor?, foregroundColor: UIColor?, cursorColor: UIColor?, cursorShape: String?, fontLigature: String?) {
        DispatchQueue.main.async { // SwiftTerm changes to the UI must happen on the main thread
            if ((fontSize != nil) && (fontSize != self.terminalFontSize)) || ((fontName != nil) && (fontName != self.terminalFontName)) {
                if (fontSize != nil) && (fontSize != self.terminalFontSize) {
                    self.terminalFontSize = fontSize
                }
                if (fontName != nil) && (fontName != self.terminalFontName) {
                    NSLog("configWindow, setting font: \(fontName)")
                    self.terminalFontName = fontName
                    self.editorToolbar.symbolFontName = fontName!
                }
                if let terminalFont = UIFont(name: self.terminalFontName ?? factoryFontName, size: CGFloat(self.terminalFontSize ?? factoryFontSize)) {
                    NSLog("configWindow, setting terminalFont: \(terminalFont)")
                    self.terminalView?.font = terminalFont
                    self.basicCharWidth = NSAttributedString(string: "m", attributes: [.font: self.terminalView?.font]).size().width
                }
            }
            if let backgroundColor = backgroundColor {
                self.terminalBackgroundColor = backgroundColor
                self.terminalView?.backgroundColor = backgroundColor
                self.terminalView?.inputAccessoryView?.backgroundColor = PhoneKeyboardToolbar.isCustom ? .clear : backgroundColor
                self.window?.rootViewController?.view.backgroundColor = backgroundColor
                self.terminalView?.nativeBackgroundColor = backgroundColor
                // We need to act on the getTerminal() colors as well, otherwise the default color is not very visible.
                self.terminalView?.getTerminal().backgroundColor = (backgroundColor.toSwiftTermColor())
            }
            if let foregroundColor = foregroundColor {
                self.terminalForegroundColor = foregroundColor
                self.terminalView?.tintColor = foregroundColor
                self.terminalView?.nativeForegroundColor = foregroundColor
                self.terminalView?.getTerminal().foregroundColor = (foregroundColor.toSwiftTermColor())
            }
            if let cursorColor = cursorColor {
                self.terminalCursorColor = cursorColor
                self.terminalView?.caretColor = cursorColor
                self.terminalView?.getTerminal().cursorColor = cursorColor.toSwiftTermColor()
                self.terminalView?.selectedTextBackgroundColor = cursorColor.makeTransparent()
            }
            if let cursorShape = cursorShape {
                self.terminalCursorShape = cursorShape
                self.terminalView?.setCursorStyle(shape: cursorShape.lowercased())
            }
            // Update COLORFGBG depending on new color:
            if (foregroundColor != nil ) || (backgroundColor != nil) {
                let fg = foregroundColor ?? self.terminalForegroundColor ?? UIColor.placeholderText.resolvedColor(with: self.traitCollection)
                let bg = backgroundColor ?? self.terminalBackgroundColor ?? UIColor.systemBackground.resolvedColor(with: self.traitCollection)
                self.setEnvironmentFGBG(foregroundColor: fg, backgroundColor: bg)
            }
            // TODO: ligatures are activated by default. I'm not sure how to deactivate them with SwiftTerm
            if (fontLigature != nil) {
                self.terminalFontLigature = fontLigature
            }
            NotificationCenter.default.post(name: .init("terminalThemeChanged"), object: self.terminalView)
        }
    }
    
    func keepDirectoryAfterShortcut() {
        resetDirectoryAfterCommandTerminates = ""
    }
    
    // Creates the iOS 13 Font picker, returns the name of the font selected.
    func pickFont() -> String? {
        fontSelectionCompleted = DispatchSemaphore(value: 0)
        DispatchQueue.main.sync {
            selectedFont = ""
            let configuration = UIFontPickerViewController.Configuration()
            configuration.includeFaces = true
            // Installed terminal fonts do not always declare the monospace trait.
            configuration.filteredTraits = []
            fontPicker = UIFontPickerViewController(configuration: configuration)
            fontPicker.delegate = self
            window?.rootViewController?.present(fontPicker, animated: false)
            fontPicker.presentationController?.delegate = self
        }
        fontSelectionCompleted.wait()
        return selectedFont.isEmpty ? nil : selectedFont
    }

    func finishFontSelection(_ name: String?) {
        selectedFont = name ?? ""
        let complete = {
            self.terminalView?.becomeFirstResponder()
            self.fontSelectionCompleted.signal()
        }
        if let root = window?.rootViewController, root.presentedViewController != nil {
            root.dismiss(animated: false, completion: complete)
        } else {
            complete()
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if presentationController.presentedViewController === fontPicker {
            finishFontSelection(nil)
        }
    }

    func fontPickerViewControllerDidCancel(_ viewController: UIFontPickerViewController) {
        finishFontSelection(nil)
    }

    func fontPickerViewControllerDidPickFont(_ viewController: UIFontPickerViewController) {
        let name = viewController.selectedFontDescriptor.map { UIFont(descriptor: $0, size: 13).fontName }
        finishFontSelection(name)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pickerDispatchGroup.leave()
    }
    
    func pickFolder() {
        // https://developer.apple.com/documentation/uikit/view_controllers/providing_access_to_directories
        if #unavailable(iOS 26) {
            // This causes the document picker to freeze on iOS 26
            documentPicker.allowsMultipleSelection = true
        }
        documentPicker.delegate = self
        
        let rootVC = self.window?.rootViewController
        // Set the initial directory (doesn't always work).
        documentPicker.directoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        // Present the document picker.
        DispatchQueue.main.async {
            rootVC?.present(self.documentPicker, animated: false, completion: nil)
        }
        pickerDispatchGroup.enter()
        pickerDispatchGroup.wait()
    }
    
    func pickFile() {
        if #unavailable(iOS 26) {
            documentPicker.allowsMultipleSelection = false
        }
        documentPicker.delegate = self
        
        let rootVC = self.window?.rootViewController
        // Set the initial directory (it doesn't always work)
        documentPicker.directoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        // Present the document picker.
        DispatchQueue.main.async {
            rootVC?.present(self.documentPicker, animated: false, completion: nil)
        }
        pickerDispatchGroup.enter()
        pickerDispatchGroup.wait()
    }
    
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        // Present the Document View Controller for the first document that was picked.
        // If you support picking multiple items, make sure you handle them all.
        let newDirectory = urls[0]
        // NSLog("changing directory to: \(newDirectory.path.replacingOccurrences(of: " ", with: "\\ "))")
        let isSecuredURL = newDirectory.startAccessingSecurityScopedResource()
        let isReadable = FileManager().isReadableFile(atPath: newDirectory.path)
        guard isSecuredURL && isReadable else {
            showAlert("Error", message: "Could not access folder.")
            pickerDispatchGroup.leave()
            return
        }
        // If it's on iCloud, download the directory content
        if (!downloadRemoteFile(fileURL: newDirectory)) {
            if (isSecuredURL) {
                newDirectory.stopAccessingSecurityScopedResource()
            }
            NSLog("Couldn't download \(newDirectory), stopAccessingSecurityScopedResource")
            pickerDispatchGroup.leave()
            return
        }
        // Store two things at the App level:
        // - the bookmark for the URL
        // - a nickname for the bookmark (last component of the URL)
        // The user can edit the nickname later.
        // the bookmark is only stored once, the nickname is stored each time:
        storeBookmark(fileURL: newDirectory)
        storeName(fileURL: newDirectory)
        // Call cd_main instead of ios_system("cd dir") to avoid closing streams.
        if (newDirectory.isDirectory) {
            changeDirectory(path: newDirectory.path) // call cd_main and checks secured bookmarked URLs
            if (newDirectory.path != currentDirectory) {
                previousDirectory = currentDirectory
                currentDirectory = newDirectory.path
            }
        }
        pickerDispatchGroup.leave()
    }
    
    private func suspendTerminalForMedia() -> () -> Void {
        guard let terminal = terminalView, terminal.isFirstResponder else { return {} }
        terminal.resignFirstResponder()
        return { [weak self, weak terminal] in
            guard let self = self, let terminal = terminal, let window = self.window,
                  self.windowScene?.activationState == .foregroundActive,
                  window.isKeyWindow, terminal.window === window else { return }
            func hasFirstResponder(_ view: UIView) -> Bool {
                return view.isFirstResponder || view.subviews.contains(where: hasFirstResponder)
            }
            // A field selected while the media was open keeps its focus.
            guard !hasFirstResponder(window) else { return }
            terminal.becomeFirstResponder()
        }
    }

    func play_media(arguments: [String]?) -> Int32 {
        guard (arguments != nil) else { return -1 }
        guard (arguments!.count >= 2) else { return -1 } // There must be at least one file
        // copy arguments:
        let path = arguments![1]
        if (FileManager().fileExists(atPath: path)) {
            let url = URL(fileURLWithPath: path)
            // Create an AVPlayer, passing it the HTTP Live Streaming URL.
            avplayer = AVPlayer(url: url)
            
            // Create a new AVPlayerViewController and pass it a reference to the player.
            avcontroller = AVPlayerViewController()
            guard (avcontroller != nil) else {
                return -1
            }
            guard (avplayer != nil) else {
                return -1
            }
            // Doesn't do anything, should start PiP when going to background:
            // Works differently on iPhones and iPads?
            avcontroller!.canStartPictureInPictureAutomaticallyFromInline = true
            avcontroller!.allowsPictureInPicturePlayback = true
            avcontroller!.delegate = self
            avControllerPiPEnabled = false
            avplayer?.allowsExternalPlayback = true
            // Do we have a title?
            let asset = AVAsset(url: url)
            let metadata = asset.commonMetadata
            let titleID = AVMetadataIdentifier.commonIdentifierTitle
            let titleItems = AVMetadataItem.metadataItems(from: metadata,
                                                          filteredByIdentifier: titleID)
            if (titleItems.count == 0) {
                // No title present, let's use the file name:
                let titleMetadata = AVMutableMetadataItem()
                titleMetadata.identifier = AVMetadataIdentifier.commonIdentifierTitle
                titleMetadata.locale = NSLocale.current
                titleMetadata.value = arguments![1] as (NSCopying & NSObjectProtocol)?
                avplayer?.currentItem?.externalMetadata = [titleMetadata]
            }
            
            avcontroller!.player = avplayer
            
            // Modally present the player and call the player's play() method when complete.
            let rootVC = self.window?.rootViewController
            DispatchQueue.main.async {
                guard let rootVC = rootVC, rootVC.presentedViewController == nil else { return }
                self.restorePlayerFocus = self.suspendTerminalForMedia()
                rootVC.present(self.avcontroller!, animated: true) {
                    self.avplayer!.play()
                }
            }
            return 0
        } else {
            // File not found.
            if !path.hasPrefix("-") {
                fputs("play: file " + path + "not found\n", thread_stderr)
            }
            fputs("usage: play file\n", thread_stderr)
            return -1
        }
    }
    
    private var workerPreviewDirectory: URL?

    @discardableResult
    fileprivate func showPreview(_ url: URL, temporaryDirectory: URL? = nil) -> Int32 {
        guard let root = window?.rootViewController, root.presentedViewController == nil,
              workerPreviewDirectory == nil else {
            if let directory = temporaryDirectory { try? FileManager.default.removeItem(at: directory) }
            return EBUSY
        }
        let preview = UIDocumentInteractionController(url: url)
        preview.delegate = self
        workerPreviewDirectory = temporaryDirectory
        restorePreviewFocus = suspendTerminalForMedia()
        if !preview.presentPreview(animated: false) {
            finishPreview()
            return EIO
        }
        return 0
    }

    func preview(arguments: [String]?) -> Int32 {
        guard (arguments != nil) else { return -1 }
        guard (arguments!.count >= 2) else { return -1 } // There must be at least one command
        // copy arguments:
        let path = arguments![1]
        if (FileManager().fileExists(atPath: path)) {
            let url = URL(fileURLWithPath: path)
            DispatchQueue.main.async { self.showPreview(url) }
            return 0
        } else {
            // File not found.
            if !path.hasPrefix("-") {
                fputs("view: file " + path + " not found\n", thread_stderr)
            }
            fputs("usage: view file\n", thread_stderr)
            return -1
        }
    }
    
    func stopRepeating() {
        DispatchQueue.main.async {
            self.timer.invalidate()
            self.lastExecution = .distantPast
            self.nextExecution = .distantFuture
            self.scheduledCommand = ""
            self.scheduleInterval = 0
        }
    }
    
    func showRepeatingCommand() {
        if (!self.timer.isValid) {
            fputs("No currently scheduled command\n", thread_stdout)
            return
        }
        fputs("Scheduled command: \(scheduledCommand)\nRepeat every: \(scheduleInterval) seconds\n", thread_stdout)
        let dateFormatter = DateFormatter()
        dateFormatter.timeStyle = .medium
        if (lastExecution != .distantPast) {
            fputs("Last executed at: \(dateFormatter.string(from: lastExecution)).\n", thread_stdout)
        } else {
            fputs("Not executed yet.\n", thread_stdout)
        }
        if (nextExecution != .distantFuture) {
            while (self.nextExecution <= .now) {
                self.nextExecution += TimeInterval(scheduleInterval)
            }
            let delay = nextExecution.timeIntervalSinceNow
            let formattedDelay = String(format: "%.2f", delay)
            fputs("Next execution at: \(dateFormatter.string(from: nextExecution)), in \(formattedDelay) seconds\n", thread_stdout)
        }
    }
    
    func repeatCommand(interval: Float, command: String) {
        // These are all local input-output streams that also send to the window.
        // If multiple commands are running, things are going to be messy.
        DispatchQueue.main.async {
            if (self.timer.isValid) {
                self.timer.invalidate()
            }
            self.scheduledCommand = command
            self.scheduleInterval = interval
            self.lastExecution = .distantPast
            self.nextExecution = .now + TimeInterval(interval)
            self.timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(interval), repeats: true) { _ in
                if (!self.stdout_active) {
                    let stdout_pipe = Pipe()
                    stdout_pipe.fileHandleForReading.readabilityHandler = self.onStdout
                    let stdout_file = fdopen(stdout_pipe.fileHandleForWriting.fileDescriptor, "w")
                    if (stdout_file != nil) {
                        // we need to have a stdin, even if we won't use it.
                        let stdin_pipe = Pipe()
                        let stdin_file = fdopen(stdin_pipe.fileHandleForReading.fileDescriptor, "r")
                        ios_switchSession(self.shellContext?.bytes)
                        ios_setContext(self.shellContext?.bytes)
                        ios_setStreams(stdin_file, stdout_file, stdout_file)
                        // don't run the scheduled command if another command is already running
                        // (either one from the user or another run of the scheduled command)
                        // This is to avoid messy screens, and to avoid system overload if the
                        // scheduled command takes longer to complete than the interval.
                        self.stdout_active = true
                        self.lastExecution = .now
                        self.nextExecution += TimeInterval(interval)
                        let pid = ios_fork()
                        _ = ios_system(command.decomposedStringWithCanonicalMapping)
                        ios_waitpid(pid)
                        fflush(thread_stdout)
                        let closeTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) {_ in
                            fflush(thread_stdout)
                            do {
                                try stdout_pipe.fileHandleForWriting.close()
                                try stdout_pipe.fileHandleForReading.close()
                                // These need to be reset to nil, otherwise it won't work:
                                thread_stdin = nil
                                thread_stdout = nil
                                thread_stderr = nil
                                self.stdout_active = false
                            }
                            catch {
                                NSLog("Error in closing stdout_pipe in repeatCommand: \(error)")
                            }
                        }
                    } else {
                        NSLog("Unable to open stdout_pipe in repeatCommand")
                    }
                }
            }
            self.timer.fire()
        }
    }
    
    
    func documentInteractionControllerViewControllerForPreview(_ controller: UIDocumentInteractionController) -> UIViewController {
        let rootVC = self.window?.rootViewController
        if (rootVC == nil) {
            return self
        } else {
            return rootVC!
        }
    }

    func documentInteractionControllerDidEndPreview(_ controller: UIDocumentInteractionController) {
        finishPreview()
    }

    private func finishPreview() {
        if let directory = workerPreviewDirectory {
            workerPreviewDirectory = nil
            try? FileManager.default.removeItem(at: directory)
        }
        // Quick Look may still own the key window during this callback.
        let restoreFocus = restorePreviewFocus
        restorePreviewFocus = nil
        DispatchQueue.main.async {
            restoreFocus?()
        }
    }
    
    @objc func activateBrowserAction() {
        showWebView = true
        guard webView != nil else { return }
        if let url = webView!.url {
            NSLog("showWebView: \(url)")
            if url.host == "localhost" && url.path == "/wasm.html" {
                if webView!.canGoBack {
                    webView?.goBack()
                } else {
                    return
                }
            }
        }
        if let url = webView!.url {
            if (url.scheme == "file") {
                // Create a directory URL:
                let directoryURL = url.deletingLastPathComponent()
                webView?.loadFileURL(url, allowingReadAccessTo: directoryURL)
            } else if url.host == "localhost" && url.path != "/wasm.html"{
                // distant http URLs reload automatically, but local URLs must be reloaded explicitly:
                webView?.goBack()
                webView?.load(URLRequest(url: url))
            }
            NotificationCenter.default.post(name: .init("showWebView"), object: webView)
            hideKeyboard()
        }
    }
    
    func openURLInWindow(url: URL) {
        // load URL on current window.
        if (url.scheme == "file") {
            // Create a directory URL:
            let directoryURL = url.deletingLastPathComponent()
            webView?.loadFileURL(url, allowingReadAccessTo: directoryURL)
        } else {
            webView?.load(URLRequest(url: url))
        }
        NSLog("setting showWebView to true")
        showWebView = true
        NotificationCenter.default.post(name: .init("showWebView"), object: webView)
        hideKeyboard()
        internalBrowserStarted = true
        // make "showBrowser" button now visible in the toolbar
        if #available(iOS 16.0, *) {
            if (!useSystemToolbar) {
                for button in editorToolbar.items! {
                    if title(button) == "showBrowser" {
                        button.isHidden = false
                        // Works with internalbrowser, but not with jupyter-notebook. WHY?
                        NSLog("Making showBrowser button visible")
                        break
                    }
                }
            } else {
                var foundBrowser = false
                if let leftButtonGroups = terminalView?.inputAssistantItem.leadingBarButtonGroups {
                    for leftButtonGroup in leftButtonGroups {
                        for button in leftButtonGroup.barButtonItems {
                            if title(button) == "showBrowser" {
                                button.isHidden = false
                                foundBrowser = true
                                break
                            }
                        }
                    }
                }
                if (!foundBrowser) {
                    if let rightButtonGroups = terminalView?.inputAssistantItem.trailingBarButtonGroups {
                        for rightButtonGroup in rightButtonGroups {
                            for button in rightButtonGroup.barButtonItems {
                                if title(button) == "showBrowser" {
                                    foundBrowser = true
                                    button.isHidden = false
                                    break
                                }
                            }
                        }
                    }
                }
                if (foundBrowser) {
                    NSLog("We made showBrowser button visible")
                }
            }
        }
    }
    
    private func hideButton(tag: Int) -> Bool {
        if (tag == 0) { return false }
        if (tag == noneTag) { return true }
        if let regexString = self.buttonRegex[tag] {
            do {
                let regex = try NSRegularExpression(pattern: regexString, options: [])
                let matches = regex.matches(in: currentCommand, range: NSRange(currentCommand.startIndex..<currentCommand.endIndex, in: currentCommand))
                if (matches.count > 0) {
                    // one match: make this button visible.
                    return false
                }
            }
            catch {
            }
        }
        return true
    }
    
    private func restoreCommandDirectory(_ directory: String) -> Bool {
        // cd_main writes errors to the thread-local stream, not the session stream.
        let previousStderr = thread_stderr
        thread_stderr = stdout_file
        defer {
            fflush(thread_stderr)
            thread_stderr = previousStderr
        }
        "cd".withCString { command in
            directory.withCString { path in
                // cd_main reads the arguments but takes a mutable C argv.
                var argv = [UnsafeMutablePointer(mutating: command), UnsafeMutablePointer(mutating: path), nil]
                _ = cd_main(2, &argv)
            }
        }
        // cd_main can report success even if it did not change directories.
        return URL(fileURLWithPath: directory).sameFileLocation(path: FileManager.default.currentDirectoryPath)
    }

    func executeCommand(command: String, restoringDirectory: String? = nil) {
        // This line, specifically, causes a crash with the following command:
        // open shortcuts://run-shortcut?name=%EC%9C%A0%ED%8A%9C%EB%B8%8C%20%EB%B0%9B%EA%B8%B0&input=%22hi%22
        // See: https://discord.com/channels/935519150305050644/1452153688284987443/1534518700500320329
        // NSLog("executeCommand: \(command) sceneIdentifier: \(persistentIdentifier)")
        // There are 2 commands that are called directly, before going to ios_system(), because they need to.
        // We still allow them to be aliased.
        // We can't call exit through ios_system because it creates a new session
        // Also, we want to call it as soon as possible in case something went wrong
        let arguments = command.components(separatedBy: " ")
        let actualCommand = aliasedCommand(arguments[0])
        if (actualCommand == "exit") {
            closeWindow()
            // If we're here, closeWindow did not work. Clear window:
            // Calling "exit(0)" here results in a major crash (I tried).
            commandQueue.async {
                self.terminalView?.wipeContents()
                self.history.removeAll()
                self.historyPosition = 0
                let documentsUrl = try! FileManager().url(for: .documentDirectory,
                                                          in: .userDomainMask,
                                                          appropriateFor: nil,
                                                          create: true)
                FileManager().changeCurrentDirectoryPath(documentsUrl.path)
                self.currentDirectory = FileManager().currentDirectoryPath
                self.previousDirectory = FileManager().currentDirectoryPath
                // self.clearScreen()
            }
            // self.terminalView?.feed(text: self.escape + "[2J" + self.escape + "[1;1H")
            // Also clear history:
            history = []
            historyPosition = 0
            // and directories used:
            directoriesUsed = [:]
            // Also reset directory:
            if (resetDirectoryAfterCommandTerminates != "") {
                // NSLog("Calling resetDirectoryAfterCommandTerminates in exit to \(resetDirectoryAfterCommandTerminates)")
                changeDirectory(path: self.resetDirectoryAfterCommandTerminates)
                changeDirectory(path: self.resetDirectoryAfterCommandTerminates)
                self.resetDirectoryAfterCommandTerminates = ""
            } else {
                let documentsUrl = try! FileManager().url(for: .documentDirectory,
                                                          in: .userDomainMask,
                                                          appropriateFor: nil,
                                                          create: true)
                changeDirectory(path: documentsUrl.path)
                changeDirectory(path: documentsUrl.path)
            }
            commandQueue.async {
                self.printPrompt()
            }
            return
        } // exit()
        if (!command.contains("\n")) {
            // save command in history.
            // We don't store multi-line commands in history, as they create issues.
            if (history.last != command) && (command != "") {
                // only store command if different from last command
                history.append(command)
            }
            while (history.count > 100) {
                // only keep the last 100 commands
                history.removeFirst()
            }
            historyPosition = history.count
        }
        // Can't create/close windows through ios_system, because it creates/closes a new session.
        if (actualCommand == "newWindow") {
            let activity = NSUserActivity(activityType: "AsheKube.app.a-Shell.OpenDirectory")
            activity.userInfo!["url"] = URL(fileURLWithPath: FileManager().currentDirectoryPath)
            UIApplication.shared.requestSceneSessionActivation(nil, userActivity: activity, options: nil)
            printPrompt() // Needed to show that the window is ready for a new command
            return
        }
        // "normal" commands can go through ios_system
        // We use a queue to allow the system to continue running (important for commands that interact with the system, such as "config -n" and "view".
        commandQueue.async {
            // set up streams for feedback:
            // Create new pipes for our own stdout/stderr
            // Get file for stdin that can be read from
            // Create new pipes for our own stdout/stderr
            var stdin_pipe = Pipe()
            self.stdin_file = fdopen(stdin_pipe.fileHandleForReading.fileDescriptor, "r")
            var counter = 0
            while (self.stdin_file == nil) && (counter < 5) {
                DispatchQueue.main.async {
                    self.terminalView?.feed(text: "Could not create an input stream, retrying (\(counter+1))\n")
                }
                stdin_pipe = Pipe()
                self.stdin_file = fdopen(stdin_pipe.fileHandleForReading.fileDescriptor, "r")
                if (counter > 2) {
                    let ms: UInt32 = 1000
                    usleep(150 * ms)
                }
                counter += 1
            }
            if (self.stdin_file == nil) {
                DispatchQueue.main.async {
                    self.terminalView?.feed(text: "Unable to create an input stream. I give up.\n")
                }
                return
            }
            self.stdin_file_input = stdin_pipe.fileHandleForWriting
            let tty_pipe = Pipe()
            self.tty_file = fdopen(tty_pipe.fileHandleForReading.fileDescriptor, "r")
            self.tty_file_input = tty_pipe.fileHandleForWriting
            // Get file for stdout/stderr that can be written to
            var stdout_pipe = Pipe()
            counter = 0
            self.stdout_file = fdopen(stdout_pipe.fileHandleForWriting.fileDescriptor, "w")
            while (self.stdout_file == nil) && (counter < 5) {
                DispatchQueue.main.async {
                    self.terminalView?.feed(text: "Could not create an output stream, retrying (\(counter+1))\n")
                }
                stdout_pipe = Pipe()
                self.stdout_file = fdopen(stdout_pipe.fileHandleForWriting.fileDescriptor, "w")
                if (counter > 2) {
                    let ms: UInt32 = 1000
                    usleep(150 * ms)
                }
                counter += 1
            }
            if (self.stdout_file == nil) {
                DispatchQueue.main.async {
                    self.terminalView?.feed(text: "Unable to create an output stream. I give up.\n")
                }
                return
            }
            // Call the following functions when data is written to stdout/stderr.
            stdout_pipe.fileHandleForReading.readabilityHandler = self.onStdout
            self.stdout_active = true
            // Make sure we're on the right session:
            ios_switchSession(self.shellContext?.bytes)
            let terminalContext = self.shellContext?.bytes
            ios_setContext(terminalContext)
            let legacyInput = self.stdin_file
            var terminalRegistration: UnsafeMutableRawPointer?
            // Compound commands may share stdin with a reader that expects pipe EOF.
            if actualCommand == "wasmkit", command.rangeOfCharacter(from: CharacterSet(charactersIn: "\n;|&")) == nil {
                var fds: [Int32] = [-1, -1]
                if socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 {
                    if fds.allSatisfy({ fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }),
                       fcntl(fds[1], F_SETNOSIGPIPE, 1) == 0,
                       let input = fdopen(fds[0], "r") {
                        if let token = ashell_scene_register_command_input(fds[0]) {
                            terminalRegistration = token
                            self.stdin_file = input
                            let writer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
                            self.stdin_file_input = writer
                            self.commandTerminalInput = writer
                        } else {
                            fclose(input)
                            close(fds[1])
                        }
                    } else {
                        fds.forEach { _ = close($0) }
                    }
                }
            }
            // Intents running in the app (Execute Long Command) move the process directory, and ios_switchSession
            // restores this session's directory only when this thread switches sessions:
            let intentsBefore = intentSessionsState()
            if (intentsBefore.active || intentsBefore != self.intentSessionsSeen) && (self.resetDirectoryAfterCommandTerminates == ""),
               let sessionDirectory = ios_getenv("PWD") {
                FileManager().changeCurrentDirectoryPath(String(cString: sessionDirectory))
            }
            // Set COLUMNS to term width:
            setenv("COLUMNS", "\(self.width)".toCString(), 1);
            setenv("LINES", "\(self.height)".toCString(), 1);
            ios_setWindowSize(Int32(self.width), Int32(self.height), self.shellContext?.bytes)
            thread_stdin  = nil
            thread_stdout = nil
            thread_stderr = nil
            // Make sure we're running the right session
            ios_setStreams(self.stdin_file, self.stdout_file, self.stdout_file)
            ios_settty(self.tty_file)
            // Execute command (remove spaces at the beginning and end):
            // reset the LC_CTYPE (some commands (luatex) can change it):
            setenv("LC_CTYPE", "UTF-8", 1);
            setlocale(LC_CTYPE, "UTF-8");
            // Setting these breaks lualatex -- not setting them might break something else.
            // setenv("LC_ALL", "UTF-8", 1);
            // setlocale(LC_ALL, "UTF-8");
            // Restore in the selected ios_system session, not on UIKit's thread.
            // Skip dispatch if the workspace is gone; normal cleanup shows the shell prompt.
            let commands: [String]
            if let restoringDirectory, !self.restoreCommandDirectory(restoringDirectory) {
                commands = []
            } else {
                commands = command.components(separatedBy: "\n")
            }
            for command in commands {
                let arguments = command.components(separatedBy: " ")
                if let actualCommand = aliasedCommand(arguments[0]) {
                    NSLog("Received command to execute: \(actualCommand)")
                    if (actualCommand == "exit") {
                        self.closeWindow()
                        break // if "exit" didn't work, still don't execute the rest of the commands.
                    }
                    if (actualCommand == "newWindow") {
                        self.executeCommand(command: actualCommand)
                        continue
                    }
                }
                self.currentCommand = command
                DispatchQueue.main.async {
                    if (self.isToolbarVisible) {
                        if #available(iOS 16.0, *) {
                            // Show buttons depending on commands:
                            // Hide all buttons with tag == noneTag, show all buttons that match.
                            if (useSystemToolbar) {
                                self.terminalView?.inputAssistantItem.leadingBarButtonGroups.forEach { leftButtonGroup in
                                    if let representativeItem = leftButtonGroup.representativeItem {
                                        representativeItem.isHidden = self.hideButton(tag: representativeItem.tag)
                                    }
                                    leftButtonGroup.barButtonItems.forEach { button in
                                        if (self.title(button) != "showBrowser") {
                                            button.isHidden = self.hideButton(tag: button.tag)
                                        }
                                    }
                                }
                                self.terminalView?.inputAssistantItem.trailingBarButtonGroups.forEach { rightButtonGroup in
                                    if let representativeItem = rightButtonGroup.representativeItem {
                                        representativeItem.isHidden = self.hideButton(tag: representativeItem.tag)
                                    }
                                    rightButtonGroup.barButtonItems.forEach { button in
                                        if (self.title(button) != "showBrowser") {
                                            button.isHidden = self.hideButton(tag: button.tag)
                                        }
                                    }
                                }
                            } else {
                                self.editorToolbar.items?.forEach { button in
                                    if (self.title(button) != "showBrowser") {
                                        button.isHidden = self.hideButton(tag: button.tag)
                                    }
                                }
                            }
                        }
                    }
                }
                self.resultStack.removeAll()
                let workingDirectory = ios_getenv("PWD").flatMap { String(validatingUTF8: $0) }.map {
                    URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
                }
                self.interactiveCommandRestoration.bind(to: terminalContext, workingDirectory: workingDirectory)
                self.pid = ios_fork()
                DispatchQueue.main.async {
                    UIApplication.shared.isIdleTimerDisabled = true
                }
                self.interactiveCommandRunning = false // if it's interactive, ios_system will set it to true
                self.lastKeyboardInput = ""
                // decompose file names (and commands) using a decomposed (NFD) UTF8 form,
                // the keyboard uses NFC with non-English systems.
                // See: https://github.com/holzschu/a-shell/issues/995
                // And: https://developer.apple.com/forums/thread/817449
                ios_system(self.currentCommand.decomposedStringWithCanonicalMapping)
                NSLog("Returned from ios_system")
                // for long running commands, ios_waitpid eats up to 68% CPU.
                // but for short-running commands, we need it to be reactive.
                // I tried with a timer, but it didn't work (not reactive enough, fails with dash)
                ios_waitpid(self.pid)
                NSLog("Returned from ios_waitpid")
                ios_releaseThreadId(self.pid)
                DispatchQueue.main.async {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
                // NSLog("Done executing command: \(command)")
                // NSLog("Current directory: \(FileManager().currentDirectoryPath)")
            }
            if let terminalRegistration {
                ashell_scene_unregister_command_input(terminalRegistration)
                fclose(self.stdin_file)
                try? self.commandTerminalInput?.close()
                self.commandTerminalInput = nil
            }
            do {
                fclose(legacyInput)
                try stdin_pipe.fileHandleForReading.close()
                try stdin_pipe.fileHandleForWriting.close()
            }
            catch {
                NSLog("Exception in closing stdin_pipe: \(error)")
            }
            self.stdin_file_input = nil
            do {
                fclose(self.tty_file)
                try tty_pipe.fileHandleForReading.close()
                try tty_pipe.fileHandleForWriting.close()
            }
            catch {
                NSLog("Exception in closing tty_pipe: \(error)")
            }
            self.tty_file_input = nil
            // Send info to the stdout handler that the command has finished:
            let writeOpen = fcntl(stdout_pipe.fileHandleForWriting.fileDescriptor, F_GETFD)
            if (writeOpen >= 0) {
                // Pipe is still open, send information to close it, once all output has been processed.
                stdout_pipe.fileHandleForWriting.write(self.endOfTransmission.data(using: .utf8)!)
                fflush(thread_stdout)
                while (self.stdout_active) {
                    fflush(thread_stdout)
                }
            }
            do {
                fclose(self.stdout_file)
                try stdout_pipe.fileHandleForWriting.close()
                try stdout_pipe.fileHandleForReading.close()
            }
            catch {
                NSLog("Exception in closing stdout_pipe: \(error)")
            }
            if (self.closeAfterCommandTerminates) {
                self.closeAfterCommandTerminates = false
                let deviceModel = UIDevice.current.model
                if (deviceModel.hasPrefix("iPad")) {
                    let session = self.windowScene!.session
                    UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
                }
            }
            // Did the command change the current directory?
            var newDirectory = FileManager().currentDirectoryPath
            // If an intent ran meanwhile, the process directory may be its own: use this session's.
            let intentsAfter = intentSessionsState()
            if (intentsBefore.active || intentsAfter != intentsBefore), let sessionDirectory = ios_getenv("PWD") {
                newDirectory = String(cString: sessionDirectory)
            }
            self.intentSessionsSeen = intentsAfter
            if (newDirectory != self.currentDirectory) {
                self.previousDirectory = self.currentDirectory
                self.currentDirectory = newDirectory
            }
            // Did we set up a directory to restore at the end? (shortcuts do that)
            if (self.resetDirectoryAfterCommandTerminates != "") {
                // NSLog("Calling resetDirectoryAfterCommandTerminates to \(self.resetDirectoryAfterCommandTerminates)")
                if (!changeDirectory(path: self.resetDirectoryAfterCommandTerminates)) {
                    ios_switchSession(self.shellContext?.bytes)
                    ios_setContext(self.shellContext?.bytes)
                    changeDirectory(path: self.resetDirectoryAfterCommandTerminates)
                }
                self.resetDirectoryAfterCommandTerminates = ""
                self.currentDirectory = FileManager().currentDirectoryPath
            }
            // re-hide buttons after leaving command:
            DispatchQueue.main.async {
                if (self.isToolbarVisible) {
                    if #available(iOS 16.0, *) {
                        if (useSystemToolbar) {
                            // Show buttons after command is done:
                            self.terminalView?.inputAssistantItem.leadingBarButtonGroups.forEach { leftButtonGroup in
                                if let representativeItem = leftButtonGroup.representativeItem {
                                    if (representativeItem.tag != 0) {
                                        representativeItem.isHidden = !(representativeItem.tag == self.noneTag)
                                    }
                                }
                                leftButtonGroup.barButtonItems.forEach { button in
                                    if (button.tag != 0) {
                                        if (self.title(button) != "showBrowser") {
                                            button.isHidden = !(button.tag == self.noneTag)
                                        }
                                    }
                                }
                            }
                            self.terminalView?.inputAssistantItem.trailingBarButtonGroups.forEach { rightButtonGroup in
                                if let representativeItem = rightButtonGroup.representativeItem {
                                    if (representativeItem.tag != 0) {
                                        representativeItem.isHidden = !(representativeItem.tag == self.noneTag)
                                    }
                                }
                                rightButtonGroup.barButtonItems.forEach { button in
                                    if (button.tag != 0) {
                                        if (self.title(button) != "showBrowser") {
                                            button.isHidden = !(button.tag == self.noneTag)
                                        }
                                    }
                                }
                            }
                            if #available(iOS 26, *) {
                                // fix for an iOS bug: the buttons can be pushed sideways
                                self.terminalView?.inputAssistantItem.trailingBarButtonGroups[0].barButtonItems.append(UIBarButtonItem(title: "Hi", style: .plain, target: self, action: nil))
                                self.terminalView?.inputAssistantItem.trailingBarButtonGroups[0].barButtonItems.removeLast()
                            }
                        } else {
                            self.editorToolbar.items?.forEach { button in
                                if (button.tag != 0) {
                                    if (self.title(button) != "showBrowser") {
                                        button.isHidden = !(button.tag == self.noneTag)
                                    }
                                }
                            }
                            if #available(iOS 26, *) {
                                // fix for an iOS 26 bug: the buttons won't reappear unless I force a redraw of the toolbar.
                                self.editorToolbar.items?.append(UIBarButtonItem(title: "Hi", style: .plain, target: self, action: nil))
                                self.editorToolbar.items?.removeLast()
                                // re-activate long-press gesture for buttons (iOS 26 only?):
                                NSLog("activating the long press button timer, repets=false: \(self.activateLongPressForButtons())")
                            }
                        }
                    }
                }
            }
            self.currentCommand = ""
            if let identifier = self.persistentIdentifier,
               let checkpoint = InteractiveCommandRestoration.checkpointURL(for: identifier) {
                InteractiveCommandRestoration.discard(at: checkpoint)
            }
            self.pid = 0
            self.printPrompt() // Needs to be in main queue
        }
    }
    
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let cmd:String = message.body as? String else {
            // NSLog("Could not convert Javascript message: \(message.body)")
            return
        }
        // A handful should be kept for when webView is at the front (and even then?)
        // NSLog("Received JS message: \(cmd)")
        // TODO: check if these commands are used by the editors.
        if (cmd.hasPrefix("controlOff")) {
            controlOn = false
            if (!useSystemToolbar) {
                for button in editorToolbar.items! {
                    if title(button) == "control" {
                        button.isSelected = controlOn
                        break
                    }
                }
                editorToolbar.setNeedsLayout()
            } else {
                var foundControl = false
                if let leftButtonGroups = terminalView?.inputAssistantItem.leadingBarButtonGroups {
                    for leftButtonGroup in leftButtonGroups {
                        for button in leftButtonGroup.barButtonItems {
                            if title(button) == "control" {
                                foundControl = true
                                button.isSelected = controlOn
                                break
                            }
                        }
                    }
                }
                if (!foundControl) {
                    if let rightButtonGroups = terminalView?.inputAssistantItem.trailingBarButtonGroups {
                        for rightButtonGroup in rightButtonGroups {
                            for button in rightButtonGroup.barButtonItems {
                                if title(button) == "control" {
                                    button.isSelected = controlOn
                                    break
                                }
                            }
                        }
                    }
                }
            }
        } else if (cmd.hasPrefix("copy:")) {
            // copy text to clipboard. Required since simpler methods don't work with what we want to do with cut in JS.
            var string = cmd
            string.removeFirst("copy:".count)
            UIPasteboard.general.string = string
        } else if (cmd.hasPrefix("print:")) {
            // print result of JS file:
            var string = cmd
            string.removeFirst("print:".count)
            if (thread_stdout_copy != nil) {
                fputs(string, thread_stdout_copy)
            }
        } else if (cmd.hasPrefix("print_error:")) {
            // print result of JS file:
            var string = cmd
            string.removeFirst("print_error:".count)
            if (thread_stderr_copy != nil) {
                fputs(string, thread_stderr_copy)
            }
        } else if (cmd.hasPrefix("reload:")) {
            // Reload the web page:
            webView?.reloadFromOrigin()
        } else if (cmd.hasPrefix("setHomeDir:")) {
            NSLog("WASM: setHomeDir received")
            let documentsUrl = try! FileManager().url(for: .documentDirectory,
                                                      in: .userDomainMask,
                                                      appropriateFor: nil,
                                                      create: true)
            let homeurl = documentsUrl.deletingLastPathComponent();
            webView?.evaluateJavaScript("window.homedir = '\(homeurl)';")
            
        } /* else if (cmd.hasPrefix("JS Error:")) {
           // When debugging JS, output warning/error messages to a file.
           let file = "jsError.txt"
           if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
           let logFile = dir.appendingPathComponent(file)
           guard let data = cmd.data(using: String.Encoding.utf8) else { return }
           if FileManager.default.fileExists(atPath: logFile.path) {
           if let fileHandle = try? FileHandle(forWritingTo: logFile) {
           fileHandle.seekToEndOfFile()
           fileHandle.write(data)
           fileHandle.closeFile()
           }
           } else {
           do {
           try cmd.write(to: logFile, atomically: false, encoding: .utf8)
           }
           catch {
           NSLog("Error writing logfile jsError")
           }
           }
           }
           } */ else {
               // Usually debugging information
               // NSLog("JavaScript message: \(message.body)")
               // print("JavaScript message: \(message.body)")
           }
    }
    
    func storeBookmark(fileURL: URL) {
        // Store the bookmark for this object:
        do {
            let fileBookmark = try fileURL.bookmarkData(options: [],
                                                        includingResourceValuesForKeys: nil,
                                                        relativeTo: nil)
            let storedBookmarksDictionary =  UserDefaults.standard.dictionary(forKey: "fileBookmarks") ?? [:]
            // let groupBookmarksDictionary = UserDefaults(suiteName: appGroupID)?.dictionary(forKey: "fileBookmarks")
            // if (groupBookmarksDictionary != nil) {
            //     storedBookmarksDictionary.merge(groupBookmarksDictionary!, uniquingKeysWith: { (current, _) in current })
            // }
            var mutableBookmarkDictionary : [String:Any] = storedBookmarksDictionary
            mutableBookmarkDictionary.updateValue(fileBookmark, forKey: fileURL.path)
            UserDefaults.standard.set(mutableBookmarkDictionary, forKey: "fileBookmarks")
            UserDefaults(suiteName: appGroupID)?.set(mutableBookmarkDictionary, forKey: "fileBookmarks")
        }
        catch {
            NSLog("Could not bookmark this file: \(fileURL)")
        }
    }
    
    func storeName(fileURL: URL) {
        // Find the bookmark name:
        var name = fileURL.lastPathComponent
        // if this folder is the iCloud folder of an app, we use the app iCloud name to have a better bookmark name:
        if (name == "Documents") && fileURL.path.contains("Mobile Documents") {
            let components = fileURL.pathComponents
            if (components.count > 2) {
                let beforeLastComponent = components[components.count - 2]
                if UUID(uuidString: beforeLastComponent) == nil {
                    name = beforeLastComponent
                }
            }
        }
        // if the file is a mounted volume, store the volume name:
        // Seems to work: https://github.com/holzschu/a-shell/issues/1030#issuecomment-4689110618
        do {
            let info = try fileURL.resourceValues(forKeys: [.isVolumeKey, .volumeNameKey])
            if (info.isVolume != nil) && (info.isVolume!) {
                if info.volumeName != nil {
                    name = info.volumeName!
                }
            }
        }
        catch {
            NSLog("Unable to get the volume name: \(error)")
        }
        var storedNamesDictionary = UserDefaults.standard.dictionary(forKey: "bookmarkNames") ?? [:]
        // let groupNamesDictionary = UserDefaults(suiteName: appGroupID)?.dictionary(forKey: "bookmarkNames")
        // if (groupNamesDictionary != nil) {
        //     storedNamesDictionary.merge(groupNamesDictionary!, uniquingKeysWith: { (current, _) in current })
        // }
        // Does "name" alrady exist? If so create a unique name:
        var newName = name
        var counter = 0
        var existingURLPath = storedNamesDictionary[newName]
        while (existingURLPath != nil) {
            let existingPath = existingURLPath as! String
            // the name already exists
            NSLog("Name \(newName) already exists.")
            if (fileURL.sameFileLocation(path: existingPath)) {
                if (thread_stderr != nil) {
                    fputs("Already bookmarked as \(newName).\n", thread_stderr)
                }
                return // it's already there, don't store
            }
            counter += 1;
            newName = name + "_" + "\(counter)"
            existingURLPath = storedNamesDictionary[newName]
        }
        var mutableNamesDictionary : [String:Any] = storedNamesDictionary
        mutableNamesDictionary.updateValue(fileURL.path, forKey: newName)
        UserDefaults.standard.set(mutableNamesDictionary, forKey: "bookmarkNames")
        UserDefaults(suiteName: appGroupID)?.set(mutableNamesDictionary, forKey: "bookmarkNames")
        if (thread_stderr != nil) {
            fputs("Bookmarked as \(newName).\n", thread_stderr)
        }
    }
    
    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        NSLog("Scene, continue: userActivity.activityType = \(userActivity.activityType)")
        if userActivity.activityType == "AsheKube.app.a-Shell.ExecuteCommand" {
            // NSLog("scene/continue, userActivity.userInfo = \(userActivity.userInfo)")
            if (currentCommand != "") {
                // a command is already running in this window. Open a new one:
                UIApplication.shared.requestSceneSessionActivation(nil, userActivity: userActivity, options: nil)
                return
            }
            // set directory to a safer place:
            resetDirectoryAfterCommandTerminates = FileManager().currentDirectoryPath
            if let groupUrl = FileManager().containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
                changeDirectory(path: groupUrl.path)
            }
            if let fileURL: NSURL = userActivity.userInfo!["url"] as? NSURL {
                // single command (probably won't be needed after)
                if var commandSent = fileURL.absoluteString {
                    let prefix = fileURL.scheme ?? ""
                    commandSent.removeFirst(prefix.count + 1)
                    if (commandSent.hasPrefix("//")) {
                        commandSent.removeFirst("//".count)
                    }
                    commandSent = commandSent.removingPercentEncoding!
                    // Set working directory to a safer place (also used by URL calls and extension shortcuts):
                    closeAfterCommandTerminates = false
                    if let closeAtEnd = userActivity.userInfo!["closeAtEnd"] as? String {
                        if (closeAtEnd == "true") {
                            closeAfterCommandTerminates = true
                        }
                    }
                    // Display the shortcut on screen:
                    DispatchQueue.main.async {
                        self.terminalView?.feed(text: "Executing Shortcut: \(commandSent.replacingOccurrences(of: "\n", with: "\n\r"))")
                    }
                    NSLog("Command to execute: " + commandSent)
                    executeCommand(command: commandSent)
                }
            }
        }
    }
    
    func scene(_ scene: UIScene, didUpdate userActivity: NSUserActivity) {
        NSLog("Scene, didUpdate: userActivity.activityType = \(userActivity.activityType)")
    }
    
    func restoreFontVariables(scene: UIScene) {
        // If there is no userInfo and no stateRestorationActivity:
        // On the first run, one of these are null, so we return.
        guard (scene.session.stateRestorationActivity != nil) else { return }
        guard let userInfo = scene.session.stateRestorationActivity!.userInfo else { return }
        // Window preferences, stored on a per-session basis:
        if (userInfo["terminalFontDefault"] as? String) == TerminalFonts.savedName,
           (userInfo["terminalFontSizeDefault"] as? Float) == TerminalFonts.savedSize,
           let fontSize = userInfo["fontSize"] as? Float {
            terminalFontSize = fontSize
        }
        if (userInfo["terminalFontDefault"] as? String) == TerminalFonts.savedName,
           (userInfo["terminalFontSizeDefault"] as? Float) == TerminalFonts.savedSize,
           let fontName = userInfo["fontName"] as? String {
            terminalFontName = fontName
        }
        if TerminalPrompts.savedName == (userInfo["terminalPromptDefault"] as? String ?? "custom"),
           let prompt = userInfo["terminalPrompt"] as? String, TerminalPrompts.names.contains(prompt) {
            terminalPromptName = prompt
        }
        let savedTheme = TerminalThemes.savedName
        let previousDefault = userInfo["terminalThemeDefault"] as? String ?? ""
        if (savedTheme ?? "") == previousDefault && (savedTheme.map { (try? TerminalThemes.load($0)) != nil } ?? true) {
            let theme = userInfo["terminalTheme"] as? String
            if let theme = theme { restoreTheme(theme.isEmpty ? nil : theme) }
            // Keep the system fallback if a window's theme file has disappeared.
            if theme == nil || theme == terminalThemeName {
                // We store colors as hex strings:
                if let backgroundColor = userInfo["backgroundColor"] as? String, !backgroundColor.isEmpty {
                    terminalBackgroundColor = UIColor(hexString: backgroundColor)
                }
                if let foregroundColor = userInfo["foregroundColor"] as? String, !foregroundColor.isEmpty {
                    terminalForegroundColor =  UIColor(hexString: foregroundColor)
                }
                if let cursorColor = userInfo["cursorColor"] as? String, !cursorColor.isEmpty {
                    terminalCursorColor = UIColor(hexString: cursorColor)
                }
            }
        }
        if let cursorShape = userInfo["cursorShape"] as? String {
            terminalCursorShape = cursorShape
        }
        if let fontLigature = userInfo["fontLigature"] as? String {
            terminalFontLigature = fontLigature
        }
    }
    
    func restoreHistoryAndDirectories(scene: UIScene) {
        if let userInfo = scene.session.stateRestorationActivity?.userInfo {
            NSLog("Restoring history, previousDir, currentDir:")
            if let historyData = userInfo["history"] {
                history = historyData as! [String]
            } else {
                history = UserDefaults.standard.array(forKey: "history") as? [String] ?? []
            }
            historyPosition = history.count
            directoriesUsed = UserDefaults.standard.dictionary(forKey: "directoriesUsed") as? [String:Int] ?? [:]
            // NSLog("set history to \(history)")
            // NSLog("set directoriesUsed to \(directoriesUsed)")
            if let previousDirectoryData = userInfo["prev_wd"] {
                if let previousDirectory = previousDirectoryData as? String {
                    NSLog("got previousDirectory as \(previousDirectory)")
                    if (FileManager().fileExists(atPath: previousDirectory) && FileManager().isReadableFile(atPath: previousDirectory)) {
                        NSLog("set previousDirectory to \(previousDirectory)")
                        // Call cd_main instead of executeCommand("cd dir") to avoid closing a prompt and history.
                        ios_switchSession(self.shellContext?.bytes)
                        ios_setContext(self.shellContext?.bytes)
                        changeDirectory(path: previousDirectory) // call cd_main and checks secured bookmarked URLs
                    }
                }
            }
            if let currentDirectoryData = userInfo["cwd"] {
                if var currentDirectory = currentDirectoryData as? String {
                    NSLog("got currentDirectory as \(currentDirectory)")
                    if (!FileManager().fileExists(atPath: currentDirectory) || !FileManager().isReadableFile(atPath: currentDirectory)) {
                        // The directory does not exist anymore (often home directory, changes after reinstall)
                        do {
                            currentDirectory = try FileManager().url(for: .documentDirectory,
                                                                     in: .userDomainMask,
                                                                     appropriateFor: nil,
                                                                     create: true).path
                            NSLog("reset currentDirectory to \(currentDirectory)")
                        }
                        catch {
                            NSLog("Could not get currentDirectory from FileManager()")
                        }
                    }
                    if (FileManager().fileExists(atPath: currentDirectory) && FileManager().isReadableFile(atPath: currentDirectory)) {
                        NSLog("set currentDirectory to \(currentDirectory)")
                        // Call cd_main instead of executeCommand("cd dir") to avoid closing a prompt and history.
                        ios_switchSession(self.shellContext?.bytes)
                        ios_setContext(self.shellContext?.bytes)
                        changeDirectory(path: currentDirectory) // call cd_main and checks secured bookmarked URLs
                    }
                }
            }
        }
    }
    
    func restoreEnvironment(scene: UIScene) {
        // We restore the environment variables to their previous values.
        // Useful for virtual Python environments
        // If the app was reinstalled, paths to files are not valid anymore, so we don't set them.
        // We never touch system environment variables like HOME and APPDIR.
        if let userInfo = scene.session.stateRestorationActivity?.userInfo {
            var path = String(utf8String: getenv( "PATH"))
            var pathChanged = false
            if let environmentVariables = userInfo["environ"] as? [String] {
                var virtualEnvironmentGone = false
                for variable in environmentVariables {
                    let components = variable.split(separator:"=", maxSplits: 1)
                    if components.count <= 0 { continue }
                    let name = String(components[0])
                    var value = ""
                    if (components.count >= 2) {
                        value = String(components[1])
                    }
                    if name == "HOME" { continue }
                    if name == "APPDIR" { continue }
                    // Don't override PATH, MANPATH, PERL5LIB, TZ...
                    // PATH itself will be dealt with separately
                    if (value.hasPrefix("/") && (value.contains(":"))) { continue }
                    // Don't override PERL_MB_OPT, PERL_MM_OPT, TERMINFO either:
                    if name == "PERL_MB_OPT" { continue }
                    if name == "PERL_MM_OPT" { continue }
                    if name == "TZ" { continue }
                    if name == "NODE_PATH" { continue }
                    if name == "NPM_CONFIG_PREFIX" { continue }
                    if name == "TERMINFO" { continue }
                    // Don't override APPVERSION and others:
                    if name == "APPNAME" { continue }
                    if name == "APPVERSION" { continue }
                    if name == "APPBUILDNUMBER" { continue }
                    // Do not restore SSH_AUTH_SOCK, since ssh-agent is not running anymore.
                    if name == "SSH_AUTH_SOCK" {
                        // Do not remove the old socket, as ssh-agent could still be running.
                        // unlink(value); // close the old socket
                        continue
                    }
                    // Do not restore ASHELL_HOST_COMMANDS for now.
                    if name == "ASHELL_HOST_COMMANDS" {
                        continue
                    }
                    if (name == "TERM") && (value == "dumb") { continue }
                    if (name == "TERM") && (value == "xterm") { continue }
                    // Env vars that are files:
                    if (value.hasPrefix("/") && (!value.contains(":"))) {
                        // This variable might be a file or directory. Check it exists first:
                        if (!FileManager().fileExists(atPath: value)) {
                            // NSLog("Skipping \(name) = \(value) (not here)")
                            if (name == "VIRTUAL_ENV") {
                                // We had a virtual environment set, but pointing to a directory that no longer exists
                                // Since _OLD_VIRTUAL_PATH is usually before VIRTUAL_ENV in the list of variables,
                                // it has already been set by now. We set this boolean to erase it.
                                virtualEnvironmentGone = true
                            }
                            continue
                        }
                    }
                    // NSLog("setenv \(components[0]) \(components[1])")
                    // These are user-defined environment variables, we keep them:
                    setenv(name, value, 1)
                }
                // The virtual environment is not in the right place anymore, get the PATH variable back to the correct value
                if (virtualEnvironmentGone) {
                    unsetenv("_OLD_VIRTUAL_PATH")
                    unsetenv("_OLD_VIRTUAL_PS1")
                }
            }
            // Change in the default value for this variable:
            if let compileOptionsC = getenv("CCC_OVERRIDE_OPTIONS") {
                if let compileOptions = String(utf8String: compileOptionsC) {
                    // previous versions of CCC_OVERRIDE_OPTIONS, replace with the latest:
                    if (compileOptions.isEqual("#^--target")
                        || compileOptions.isEqual("#^--target=wasm32-wasi")
                        || compileOptions.isEqual("#^--target=wasm32-wasip1 ^-fwasm-exceptions +-lunwind")) {
                        if #available(iOS 18.0, *) {
                            setenv("CCC_OVERRIDE_OPTIONS", "#^--target=wasm32-wasip1 ^-fwasm-exceptions ^-mllvm=-wasm-use-legacy-eh=false +-lunwind", 1)
                        } else {
                            setenv("CCC_OVERRIDE_OPTIONS", "#^--target=wasm32-wasip1 ^-fwasm-exceptions ^-mllvm=-wasm-use-legacy-eh=true  +-lunwind", 1)
                        }
                    }
                }
            }
            // Only restore the parts of PATH that are not the main path (before and after),
            // and make sure that each directory exists.
            if let beforePath = userInfo["beforePath"] as? String {
                let components = beforePath.components(separatedBy: ":")
                var prefix:String = ""
                for dir in components {
                    if (dir.count == 0) { continue } // empty string, can happen.
                    if (prefix.contains(dir + ":")) { continue } // Don't add a directory more than once.
                    if (FileManager().fileExists(atPath: dir)) {
                        prefix = prefix + dir + ":"
                    }
                }
                if (prefix.count > 0) {
                    if (path == nil) {
                        path = prefix
                    } else {
                        path = prefix + path!
                    }
                    pathChanged = true
                }
            }
            if let afterPath = userInfo["afterPath"] as? String {
                let components = afterPath.components(separatedBy: ":")
                var suffix:String = ""
                for dir in components {
                    // Don't add a string more than once:
                    if (dir.count == 0) { continue } // empty string, can happen.
                    if (suffix.isEqual(":" + dir)) { continue }
                    if (suffix.contains(":" + dir + ":")) { continue }
                    if (path != nil) {
                        if (path!.contains(dir + ":")) { continue } // Don't add a string that is already in path
                    }
                    if (FileManager().fileExists(atPath: dir)) {
                        suffix = suffix + ":" + dir
                    }
                }
                if (suffix.count > 0) {
                    if (path == nil) {
                        path = suffix
                    } else {
                        if (!path!.hasSuffix(":") && !suffix.hasPrefix(":")) {
                            path = path! + ":" + suffix
                        } else {
                            if (path!.hasSuffix(":") && suffix.hasPrefix(":")) {
                                path!.removeLast()
                            }
                            path = path! + suffix
                        }
                    }
                    pathChanged = true
                }
            }
            if (pathChanged) {
                setenv("PATH", path, 1)
            }
        }
    }
    
    func restartPreviousCommand(scene: UIScene) {
        if let userInfo = scene.session.stateRestorationActivity?.userInfo {
            // restart the current command if one was running before
            let currentCommandData = userInfo["currentCommand"]
            if let storedCommand = currentCommandData as? String {
                if (storedCommand.count > 0) {
                    // We only restart vim commands (and dash). Other commands are just creating issues, unless we could save their status.
                    // Safety check: is the vim session file still there?
                    // I could have been removed by the system, or by the user.
                    // TODO: also check that files are still available / no
                    if (storedCommand.hasPrefix("vim -S ")) {
                        // We counter it by restoring TERM before starting Vim:
                        if let storedTermC = getenv("TERM") {
                            if let storedTerm = String(utf8String: storedTermC) {
                                if storedTerm == "dumb" {
                                    setenv("TERM", "xterm-256color", 1)
                                }
                            }
                        }
                        NSLog("Restarting session with \(storedCommand)")
                        var sessionFile = storedCommand
                        sessionFile.removeFirst("vim -S ".count)
                        if (sessionFile.hasPrefix("~")) {
                            sessionFile.removeFirst("~".count)
                            let documentsUrl = try! FileManager().url(for: .documentDirectory,
                                                                      in: .userDomainMask,
                                                                      appropriateFor: nil,
                                                                      create: true)
                            let homeUrl = documentsUrl.deletingLastPathComponent()
                            sessionFile = homeUrl.path + sessionFile
                        }
                        if (FileManager().fileExists(atPath: sessionFile)) {
                            if (UserDefaults.standard.bool(forKey: "restart_vim")) {
                                /* We only restart vim commands, and only if the user asks for it.
                                 Everything else is creating problems.
                                 Basically, we can only restart commands if we can save their status. */
                                // The preference is set to false by default, to avoid beginners trapped in Vim
                                NSLog("sceneDidBecomeActive, Restoring command: \(storedCommand)")
                                self.currentCommand = storedCommand
                                commandQueue.async {
                                    self.executeCommand(command: storedCommand)
                                }
                            }
                        } else {
                            NSLog("Could not find session file at \(sessionFile)")
                        }
                    } else if (storedCommand.hasPrefix("dash ")) || (storedCommand == "dash") {
                        if (UserDefaults.standard.bool(forKey: "restart_vim")) {
                            /* We only restart vim and dash commands, and only if the user asks for it.
                             Everything else is creating problems.
                             Basically, we can only restart commands if we can save their status. */
                            NSLog("sceneDidBecomeActive, Restoring command: \(storedCommand)")
                            self.currentCommand = storedCommand
                            commandQueue.async {
                                self.executeCommand(command: storedCommand)
                            }
                        }
                    }
                }
            }
        }
    }
    
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        // Use this method to optionally configure and attach the UIWindow `window` to the provided UIWindowScene `scene`.
        // If using a storyboard, the `window` property will automatically be initialized and attached to the scene.
        // This delegate does not imply the connecting scene or session are new (see `application:configurationForConnecting:SceneSession` instead).
        // Use a UIHostingController as window root view controller
        // NSLog("Scene, willConnectTo session: \(connectionOptions)")
        NSLog("Scene, willConnectTo session.role: \(session.role)")
        if let windowScene = scene as? UIWindowScene {
            self.windowScene = windowScene
            let window = UIWindow(windowScene: windowScene)
            contentView = ContentView()
            // if session.role == .windowApplication {
            window.rootViewController = TerminalHostingController(rootView: contentView!)
            window.autoresizesSubviews = true
            self.window = window
            window.makeKeyAndVisible()
            // if #available(iOS 16.0, *) {
            //     if session.role == .windowExternalDisplayNonInteractive {
            //         window.rootViewController = UIHostingController(rootView: contentView)
            //         window.autoresizesSubviews = true
            //         self.window = window
            //         window.makeKeyAndVisible()
            //     }
            // }
            self.persistentIdentifier = session.persistentIdentifier
            if shellContext == nil {
                shellContext = Data((session.persistentIdentifier + "\0").utf8) as NSData
            }
            NSLog("Setting identifier to \(session.persistentIdentifier)")
            ios_switchSession(self.shellContext?.bytes)
            ios_setContext(self.shellContext?.bytes);
            terminalView = contentView?.terminalview.view
            // The bundled tmux client reports its option independently of mouse modes requested by pane programs.
            terminalView?.getTerminal().registerOscHandler(code: 9001) { [weak self] value in
                guard let self, self.tmuxTouchWheelCommand, value.count == 1,
                      let byte = value.first, let mode = TmuxTouchWheelMode(rawValue: byte) else { return }
                self.tmuxTouchWheelMode = mode
            }
            if let terminalFont = terminalView?.font {
                basicCharWidth = NSAttributedString(string: "m", attributes: [.font: terminalFont]).size().width
            }
            terminalView?.terminalDelegate = self
            NotificationCenter.default.removeObserver(self, name: .terminalViewControlModifierReset, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(releaseToolbarControl),
                name: .terminalViewControlModifierReset, object: terminalView)
            observeHardwareKeyboard()
            terminalView?.optionAsMetaKey = false
            /*  tell SwiftTerm to use Metal rendering:
             currently breaks the SwiftUI window dimensions on iPadOS, so deactivated
            do {
                try terminalView?.setUseMetal(true)
            }
            catch {
                NSLog("Could not activate Metal rendering")
            }
            */
            // Is the app opened from a Shortcut?
            var startedFromShortcut = false
            for userActivity in connectionOptions.userActivities {
                if (userActivity.activityType == "AsheKube.app.a-Shell.ExecuteCommand") {
                    startedFromShortcut = true
                    break
                }
            }
            // printPrompt here doesn't work yet.
            if (!toolbarShouldBeShown || (hardwareKeyboardOnly && !hardwareToolbarOverride)) {
                self.terminalView!.inputAccessoryView = self.emptyToolbar
                self.webView?.addInputAccessoryView(toolbar: self.emptyToolbar)
            } else {
                generateToolbarButtons()
                if (useSystemToolbar) {
                    self.terminalView!.inputAccessoryView = self.emptyToolbar
                    self.terminalView?.inputAssistantItem.leadingBarButtonGroups = self.leftButtonGroups
                    self.terminalView?.inputAssistantItem.trailingBarButtonGroups = self.rightButtonGroups
                    self.webView?.inputAssistantItem.leadingBarButtonGroups = self.leftButtonGroups
                    self.webView?.inputAssistantItem.trailingBarButtonGroups = self.rightButtonGroups
                } else {
                    self.terminalView!.inputAccessoryView = self.editorToolbar
                    self.webView?.addInputAccessoryView(toolbar: self.editorToolbar)
                }
                if #available(iOS 17, *) {
                    // Do not show the toolbar tip if the app has been started from a Shortcut:
                    if (!startedFromShortcut) {
                        // Do *not* show the toolbar tip if the user has already edited the toolbar
                        // (you can't show an old user a new tip)
                        if let documentsUrl = try? FileManager().url(for: .documentDirectory,
                                                                     in: .userDomainMask,
                                                                     appropriateFor: nil,
                                                                     create: true) {
                            let localConfigFile = documentsUrl.appendingPathComponent(".toolbarDefinition")
                            if !FileManager().fileExists(atPath: localConfigFile.path) {
                                NSLog("myToolbarTip status: \(myToolbarTip.status)")
                                Task { @MainActor in
                                    for await shouldDisplay in myToolbarTip.shouldDisplayUpdates {
                                        NSLog("myToolbarTip: \(shouldDisplay) status: \(myToolbarTip.status)")
                                        if shouldDisplay {
                                            if (self.terminalView != nil) {
                                                if (!useSystemToolbar) {
                                                    let controller = TipUIPopoverViewController(myToolbarTip, sourceItem: self.terminalView!.inputAccessoryView!)
                                                    controller.popoverPresentationController?.canOverlapSourceViewRect = true
                                                    let rootVC = self.window?.rootViewController
                                                    rootVC?.present(controller, animated: false)
                                                    if controller.presentingViewController != nil { self.toolbarTipController = controller }
                                                } else {
                                                    if let centerButton = terminalView?.inputAssistantItem.leadingBarButtonGroups.first?.barButtonItems.last {
                                                        NSLog("centerButton: \(centerButton)")
                                                        if let buttonView = centerButton.toolbarView {
                                                            let controller = TipUIPopoverViewController(myToolbarTip, sourceItem: buttonView)
                                                            controller.popoverPresentationController?.canOverlapSourceViewRect = true
                                                            let rootVC = self.window?.rootViewController
                                                            rootVC?.present(controller, animated: false)
                                                            if controller.presentingViewController != nil { self.toolbarTipController = controller }
                                                            
                                                        }
                                                    }
                                                }
                                            }
                                        }  else {
                                            // On an iOS 26 iPhone the keyboard's window presents the popover, so the root view controller has no presentedViewController: dismiss the tip's own controller.
                                            self.toolbarTipController?.dismiss(animated: false)
                                            self.toolbarTipController = nil
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            // The WkWebView used for browsing:
            webView = contentView?.webview.webView
            // add a contentController that is specific to each webview
            webView?.configuration.userContentController = WKUserContentController()
            webView?.configuration.userContentController.add(self, name: "aShell")
            webView?.navigationDelegate = self
            webView?.uiDelegate = self;
            webView?.isAccessibilityElement = true
            if #available(iOS 16.0, *) {
                webView?.isFindInteractionEnabled = true
            }
            // End WkWebView settings
            for error in TerminalFonts.refresh() { NSLog("%@", error) }
            // Restore colors and settings from global preference (if set):
            if let size = TerminalFonts.savedSize {
                terminalFontSize = size
            }
            if let name = TerminalFonts.savedName {
                terminalFontName = name
            }
            restoreTheme(TerminalThemes.savedName)
            if let hexColor = UserDefaults.standard.value(forKey: "backgroundColor") as? String {
                terminalBackgroundColor = UIColor(hexString: hexColor)
            }
            if let hexColor = UserDefaults.standard.value(forKey: "foregroundColor") as? String {
                terminalForegroundColor = UIColor(hexString: hexColor)
            }
            if let hexColor = UserDefaults.standard.value(forKey: "cursorColor") as? String {
                terminalCursorColor = UIColor(hexString: hexColor)
            }
            if let shape = UserDefaults.standard.value(forKey: "cursorShape") as? String {
                terminalCursorShape = shape
            }
            if let ligature = UserDefaults.standard.value(forKey: "fontLigature") as? String {
                terminalFontLigature = ligature
            }
            // restore specific values for this scene:
            restoreFontVariables(scene: scene)
            // If .profile or .bashrc exist, load them:
            for configFileName in [".profile", ".bashrc"] {
                var configFileUrl = try! FileManager().url(for: .documentDirectory,
                                                           in: .userDomainMask,
                                                           appropriateFor: nil,
                                                           create: true)
                configFileUrl = configFileUrl.appendingPathComponent(configFileName)
                if (FileManager().fileExists(atPath: configFileUrl.path)) {
                    commandQueue.async {
                        do {
                            let contentOfFile = try String(contentsOf: configFileUrl, encoding: String.Encoding.utf8)
                            let commands = contentOfFile.split(separator: "\n")
                            ios_switchSession(self.shellContext?.bytes)
                            ios_setContext(self.shellContext?.bytes);
                            thread_stdin  = nil
                            thread_stdout = nil
                            thread_stderr = nil
                            let stdin_pipe = Pipe()
                            self.stdin_file = fdopen(stdin_pipe.fileHandleForReading.fileDescriptor, "r")
                            let stdout_pipe = Pipe()
                            self.stdout_file = fdopen(stdout_pipe.fileHandleForWriting.fileDescriptor, "w")
                            // Call the following functions when data is written to stdout/stderr.
                            if (self.stdout_file != nil) {
                                stdout_pipe.fileHandleForReading.readabilityHandler = self.onStdout
                            }
                            self.stdout_active = true
                            // Make sure we're on the right session:
                            // Set COLUMNS to term width:
                            setenv("COLUMNS", "\(self.width)".toCString(), 1);
                            setenv("LINES", "\(self.height)".toCString(), 1);
                            ios_setWindowSize(Int32(self.width), Int32(self.height), self.shellContext?.bytes)
                            // Make sure we're running the right session
                            ios_setStreams(self.stdin_file, self.stdout_file, self.stdout_file)
                            for command in commands {
                                let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
                                if (trimmedCommand.count == 0) { continue } // skip white lines
                                if (trimmedCommand.hasPrefix("#")) { continue } // skip comments
                                // reset the LC_CTYPE (some commands (luatex) can change it):
                                setenv("LC_CTYPE", "UTF-8", 1);
                                setlocale(LC_CTYPE, "UTF-8");
                                executeCommandAndWait(command: trimmedCommand)
                                NSLog("Done executing command from .profile: \(command)")
                                NSLog("Current directory: \(FileManager().currentDirectoryPath)")
                                // If the .profile modified PATH, we respect its value:
                                appDependentPath = String(utf8String: getenv("PATH")) ?? ""
                                NSLog("new default path: \(appDependentPath)")
                            }
                        }
                        catch {
                            NSLog("Could not load initialization file \(configFileName): \(error.localizedDescription)")
                        }
                    }
                }
            }
            // restore window content, using commandQueue so it happens after the .profile has been loaded:
            // also move the environment variables code here (separate function?)
            let keepContent = UserDefaults.standard.bool(forKey: "keep_content")
            let normalLaunch = connectionOptions.urlContexts.isEmpty && connectionOptions.userActivities.isEmpty
                && connectionOptions.shortcutItem == nil && connectionOptions.notificationResponse == nil
            let checkpoint = InteractiveCommandRestoration.checkpointURL(for: session.persistentIdentifier)
            if keepContent {
                // commandQueue so that it is executed after the .profile loading,
                // DispatchQueue.main because SwiftTerm can crash if it receives data outside the main queue.
                // Note: if the .profile prints something, we can see that something printed twice (once by the
                // .profile, once as part of the saved terminal content).
                commandQueue.async {
                    // print("terminalData:\n\(terminalData)\n--------")
                    DispatchQueue.main.async {
                        if let terminalData = scene.session.stateRestorationActivity?.userInfo?["terminal"] as? String {
                            self.terminalView?.feed(text: terminalData.replacingOccurrences(of: "\n", with: "\n\r"))
                            // print("terminalData: \(terminalData.replacingOccurrences(of: "\n", with: "\n\r"))")
                            self.terminalView!.setPromptEnd()
                            self.windowPrintedContent = terminalData
                        }
                        self.restoreHistoryAndDirectories(scene: scene)
                        self.restoreEnvironment(scene: scene)
                    }
                }
            }
            // Resume after profile loading and optional scrollback restoration.
            if let checkpoint, normalLaunch {
                commandQueue.async {
                    DispatchQueue.main.async {
                        guard self.currentCommand.isEmpty else {
                            InteractiveCommandRestoration.discard(at: checkpoint)
                            return
                        }
                        guard let resume = InteractiveCommandRestoration.consume(from: checkpoint) else { return }
                        self.currentCommand = resume.command
                        self.executeCommand(command: resume.command, restoringDirectory: resume.workingDirectory)
                    }
                }
            } else if let checkpoint {
                InteractiveCommandRestoration.discard(at: checkpoint)
            }
            // Now load wasm.html:
            commandQueue.async { // Make sure this is loaded after the .profile + .bashrc + restoreEnvironment
                // (because it causes a crash otherwise)
                startLocalWebServer {
                    self.webView?.load(URLRequest(url: LocalServerPorts.wasmURL))
                }
            }
            // Was this window created with a purpose?
            // Case 1: url to open is inside urlContexts
            #if DEBUG
            NSLog("connectionOptions.urlContexts: \(connectionOptions.urlContexts.first)")
            #endif
            if let urlContext = connectionOptions.urlContexts.first {
                // let sendingAppID = urlContext.options.sourceApplication
                let fileURL = urlContext.url
                NSLog("url from urlContexts = \(fileURL)")
                if (fileURL.isFileURL) {
                    let isReadableWithoutSecurity = FileManager().isReadableFile(atPath: fileURL.path)
                    let isSecuredURL = fileURL.startAccessingSecurityScopedResource()
                    let isReadable = FileManager().isReadableFile(atPath: fileURL.path)
                    guard isSecuredURL && isReadable else {
                        showAlert("Error", message: "Could not access file: \(fileURL.absoluteString).")
                        return
                    }
                    // If it's on iCloud, download the directory content
                    if (!downloadRemoteFile(fileURL: fileURL)) {
                        if (isSecuredURL) {
                            fileURL.stopAccessingSecurityScopedResource()
                        }
                        NSLog("Couldn't download \(fileURL), stopAccessingSecurityScopedResource")
                        return
                    }
                    if (!isReadableWithoutSecurity) {
                        storeBookmark(fileURL: fileURL)
                    }
                    storeName(fileURL: fileURL)
                    if (fileURL.isDirectory) {
                        // it's a directory.
                        if var userInfo = scene.session.stateRestorationActivity?.userInfo {
                            NSLog("Passing the directory to sceneWillEnterForeground: \(fileURL.path)")
                            if (currentDirectory == "") {
                                currentDirectory = FileManager().currentDirectoryPath
                            }
                            userInfo["prev_wd"] = currentDirectory
                            userInfo["cwd"] = fileURL.path
                        } else {
                            NSLog("Calling changeDirectory: \(fileURL.path)")  // seldom called
                            commandQueue.async {
                                changeDirectory(path: fileURL.path) // call cd_main and checks secured bookmarked URLs
                                self.closeAfterCommandTerminates = false
                            }
                        }
                    } else {
                        // Go through commandQueue so that the command is launched *after* the .profile is executed
                        self.closeAfterCommandTerminates = true
                        // It's a file
                        // TODO: customize the command (vim, microemacs, python, clang, TeX?)
                        commandQueue.async {
                            self.executeCommand(command: "vim " + (fileURL.path.removingPercentEncoding!.replacingOccurrences(of: " ", with: "\\ ")))
                        }
                    }
                } else if ((fileURL.scheme ?? "").hasPrefix("ashell")) {
                    // NSLog("We received an URL in willConnectTo: \(fileURL.absoluteString.removingPercentEncoding)") // received "ashell://ls"
                    var command = fileURL.absoluteString
                    command.removeFirst((fileURL.scheme ?? "").count + 1)
                    if (command.hasPrefix("//")) { // either ashell://command or ashell:command
                        command.removeFirst("//".count)
                    }
                    command = command.removingPercentEncoding!
                    closeAfterCommandTerminates = false
                    // We can't go through executeCommand because the window is not fully created yet.
                    // Same reason we can't print the shortcut that is about to be executed.
                    // Set the working directory to somewhere safe:
                    // (but do not reset afterwards, since this is a new window)
                    if let groupUrl = FileManager().containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
                        changeDirectory(path: groupUrl.path)
                    }
                    commandQueue.async {
                        self.executeCommand(command: command)
                    }
                }
            }
            // Case 2: url to open is inside userActivity
            // NSLog("connectionOptions.userActivities.first: \(connectionOptions.userActivities.first)")
            // NSLog("stateRestorationActivity: \(session.stateRestorationActivity)")
            for userActivity in connectionOptions.userActivities {
                // NSLog("Found userActivity: \(userActivity)")
                // NSLog("Type: \(userActivity.activityType)")
                // These two lines cause a crash in iOS 18:
                // NSLog("URL: \(userActivity.userInfo?["url"])")
                // NSLog("UserInfo: \(userActivity.userInfo)")
                if (userActivity.activityType == "AsheKube.app.a-Shell.EditDocument") {
                    self.closeAfterCommandTerminates = true
                    window.makeKeyAndVisible() // We need it a 2nd time for keyboard to resize itself.
                    commandQueue.async {
                        if let fileURL: NSURL = userActivity.userInfo!["url"] as? NSURL {
                            // NSLog("willConnectTo: \(fileURL.path!.replacingOccurrences(of: "%20", with: " "))")
                            self.executeCommand(command: "vim " + (fileURL.path!.removingPercentEncoding!.replacingOccurrences(of: " ", with: "\\ ")))
                        } else {
                            // NSLog("Empty URL -- using backup")
                            self.executeCommand(command: "vim " + ((inputFileURLBackup?.path.removingPercentEncoding!.replacingOccurrences(of: " ", with: "\\ "))!))
                            inputFileURLBackup = nil
                        }
                    }
                } else if (userActivity.activityType == "AsheKube.app.a-Shell.OpenDirectory") {
                    if let fileURL: NSURL = userActivity.userInfo!["url"] as? NSURL {
                        //  ???
                        // .removingPercentEncoding ??
                        changeDirectory(path: fileURL.path!) // call cd_main and checks secured bookmarked URLs
                        closeAfterCommandTerminates = false
                    }
                } else if (userActivity.activityType == "AsheKube.app.a-Shell.ExecuteCommand") {
                    // If the app wasn't running, we arrive here:
                    // This can be either from open URL (ashell:command) or from Shortcuts
                    // Set working directory to a safer place (also used by shortcuts):
                    // But do not reset afterwards, since this is a new window
                    // This line causes a crash in iOS 18:
                    // NSLog("Scene, willConnectTo: userActivity.userInfo = \(userActivity.userInfo)")
                    if let groupUrl = FileManager().containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
                        changeDirectory(path: groupUrl.path)
                    }
                    if let fileURL: NSURL = userActivity.userInfo!["url"] as? NSURL {
                        // single command:
                        if var commandSent = fileURL.absoluteString {
                            commandSent.removeFirst((fileURL.scheme ?? "").count + 1)
                            if (commandSent.hasPrefix("//")) {
                                commandSent.removeFirst("//".count)
                            }
                            commandSent = commandSent.removingPercentEncoding!
                            closeAfterCommandTerminates = false
                            if let closeAtEnd = userActivity.userInfo!["closeAtEnd"] as? String {
                                if (closeAtEnd == "true") {
                                    closeAfterCommandTerminates = true
                                }
                            }
                            DispatchQueue.main.async {
                                // print the shortcut:
                                self.terminalView?.feed(text: "Executing Shortcut: \(commandSent.replacingOccurrences(of: "\n", with: "\n\r"))")
                            }
                            commandQueue.async {
                                if let groupUrl = FileManager().containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
                                    changeDirectory(path: groupUrl.path)
                                    NSLog("groupUrl: " + groupUrl.path)
                                }
                                self.executeCommand(command: commandSent)
                            }
                        }
                    }
                }
            }
            // iPads: re-activate long-press on arrow buttons when the toolbar appears:
            sceneIsInForeground = true
            if (useSystemToolbar && isToolbarVisible) {
                NotificationCenter.default.addObserver(
                    forName: UIResponder.keyboardWillChangeFrameNotification,
                    object: nil,
                    queue: nil
                ) { (notification) in
                    NSLog("keyboardWillChangeFrame: \(notification.name.rawValue): \(session.persistentIdentifier).")
                    if (!self.activateButtonsTimer.isValid) {
                        NSLog("activating the long press button timer, repets=true (KB)")
                        self.activateLongPressForButtonsWithTimer()
                    }
                }
            }
            if UserDefaults.standard.bool(forKey: "keep_content") {
                // if the window was not created with an intent, and we want to restore content,
                // we relaunch the previous command (only dash and vim)
                restartPreviousCommand(scene: scene)
            }
            NSLog("printing prompt, command: \(currentCommand)")
            if (currentCommand == "") {
                commandQueue.async {
                    DispatchQueue.main.async {
                        // Restoration may have queued a command after the profile loaded.
                        // Print only after restoring the directory and only if still idle.
                        if self.currentCommand.isEmpty {
                            self.printPrompt()
                        }
                    }
                }
            }
        }
    }
    
    
    func scene(_ scene: UIScene, openURLContexts: Set<UIOpenURLContext>) {
        NSLog("Calling openURLContexts with %@", String(describing: openURLContexts))
        for urlContext in openURLContexts {
            // Is it one of our URLs?
            let fileURL = urlContext.url
            if ((fileURL.scheme ?? "").hasPrefix("ashell")) {
                NSLog("We received an URL in openURLContexts: %@", String(describing: fileURL.absoluteString.removingPercentEncoding)) // received "ashell://ls"
                if (UIDevice.current.model.hasPrefix("iPad")) {
                    // iPad, so always open a new window to execute the command
                    let activity = NSUserActivity(activityType: "AsheKube.app.a-Shell.ExecuteCommand")
                    activity.userInfo!["url"] = fileURL
                    // create a window and execute the command:
                    UIApplication.shared.requestSceneSessionActivation(nil, userActivity: activity, options: nil)
                } else {
                    // iPhone: create the command, send it to the window once it's created.
                    var command = fileURL.absoluteString
                    command.removeFirst((fileURL.scheme ?? "").count + 1)
                    if (command.hasPrefix("//")) {
                        command.removeFirst("//".count)
                    }
                    command = command.removingPercentEncoding!
                    commandQueue.async {
                        if let groupUrl = FileManager().containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
                            changeDirectory(path: groupUrl.path)
                        }
                        self.executeCommand(command: command)
                    }
                }
                continue
            }
            // Otherwise, ensure the URL is a file URL
            if (!fileURL.isFileURL) { continue }
            NSLog("openURLContexts: %@", fileURL.path)
            let isReadableWithoutSecurity = FileManager().isReadableFile(atPath: fileURL.path)
            let isSecuredURL = fileURL.startAccessingSecurityScopedResource()
            let isReadable = FileManager().isReadableFile(atPath: fileURL.path)
            guard isSecuredURL && isReadable else {
                showAlert("Error", message: "Could not access file.")
                return
            }
            // If it's on iCloud, download the directory content
            if (!downloadRemoteFile(fileURL: fileURL)) {
                if (isSecuredURL) {
                    fileURL.stopAccessingSecurityScopedResource()
                }
                NSLog("Couldn't download %@, stopAccessingSecurityScopedResource", String(describing: fileURL))
                return
            }
            if (!isReadableWithoutSecurity) {
                storeBookmark(fileURL: fileURL)
            }
            storeName(fileURL: fileURL)
            if (fileURL.isDirectory) {
                // it's a directory.
                // TODO: customize the command (cd, other?)
                if (UIDevice.current.model.hasPrefix("iPad")) {
                    let activity = NSUserActivity(activityType: "AsheKube.app.a-Shell.OpenDirectory")
                    activity.userInfo!["url"] = fileURL
                    UIApplication.shared.requestSceneSessionActivation(nil, userActivity: activity, options: nil)
                } else {
                    // sceneWillEnterForeground will be called soon, will call cwd.
                    if var userInfo = scene.session.stateRestorationActivity?.userInfo {
                        NSLog("Passing the directory to sceneWillEnterForeground: %@", fileURL.path)
                        if (currentDirectory == "") {
                            currentDirectory = FileManager().currentDirectoryPath
                        }
                        userInfo["prev_wd"] = currentDirectory
                        userInfo["cwd"] = fileURL.path
                    } else {
                        NSLog("Calling changeDirectory: %@", fileURL.path)
                        commandQueue.async {
                            changeDirectory(path: fileURL.path) // call cd_main and checks secured bookmarked URLs
                            self.closeAfterCommandTerminates = false
                        }
                    }
                }
            } else {
                // TODO: customize the command (vim, microemacs, python, clang, TeX?)
                //  NSLog("Storing URL: \(fileURL.path)")
                let activity = NSUserActivity(activityType: "AsheKube.app.a-Shell.EditDocument")
                activity.userInfo!["url"] = fileURL
                inputFileURLBackup = fileURL // userActivity sometimes forgets the URL for iCloud files
                // Open a new tab in Vim:
                let userSettingsVim = UserDefaults.standard.string(forKey: "VimOpenFile")
                if (isVimRunning && (userSettingsVim != "window")) {
                    // NSLog("Vim is already running: \(currentCommand) settings = \(userSettingsVim)")
                    var command = escape
                    if (userSettingsVim == "tab") {
                        command += ":tabnew "
                    } else {
                        command += ":e "
                    }
                    command += fileURL.path.removingPercentEncoding!.replacingOccurrences(of: " ", with: "\\ ") + "\n"
                    if let data = command.data(using: .utf8) {
                        ios_switchSession(self.shellContext?.bytes)
                        ios_setContext(self.shellContext?.bytes);
                        ios_setStreams(self.stdin_file, self.stdout_file, self.stdout_file)
                        if (stdin_file_input != nil) {
                            stdin_file_input?.write(data)
                            return
                        }
                    }
                }
                if (UIDevice.current.model.hasPrefix("iPad")) {
                    UIApplication.shared.requestSceneSessionActivation(nil, userActivity: activity, options: nil)
                } else {
                    // Not an iPad, so no requestSceneSessionActivation().
                    commandQueue.async {
                        self.executeCommand(command: "vim " + (fileURL.path.removingPercentEncoding!.replacingOccurrences(of: " ", with: "\\ ")))
                    }
                }
            }
        }
    }
    
    func sceneDidDisconnect(_ scene: UIScene) {
        discardWebAssemblyChildren()
        editorToolbar.closeSymbols()
        arrowTipTask?.cancel()
        arrowTipTask = nil
        arrowTipTaskID = nil
        NotificationCenter.default.removeObserver(self, name: .GCKeyboardDidConnect, object: nil)
        NotificationCenter.default.removeObserver(self, name: .GCKeyboardDidDisconnect, object: nil)
        // Called as the scene is being released by the system.
        // This occurs shortly after the scene enters the background, or when its session is discarded.
        // Release any resources associated with this scene that can be re-created the next time the scene connects.
        // The scene may re-connect later, as its session was not neccessarily discarded (see `application:didDiscardSceneSessions` instead).
        // If there is a command running, tell it to quit (cleanly):
        NSLog("sceneDidDisconnect: \(self.persistentIdentifier). currentCommand= \(currentCommand)")
        if (currentCommand != "") {
            // time to send an exit code to the command
            var exitCommand = ""
            // Recognize both the raw command and the comman with arguments:
            if ((currentCommand == "bc") || currentCommand.hasPrefix("bc ")) {
                exitCommand = "\nquit"
            } else if ((currentCommand == "python") || currentCommand.hasPrefix("python ")) {
                exitCommand = "\nquit()"
            } else if ((currentCommand == "ipython") || currentCommand.hasPrefix("ipython ")) {
                exitCommand = "\nquit"
            } else if ((currentCommand == "isympy") || currentCommand.hasPrefix("isympy ")) {
                exitCommand = "\nquit"
            } else if ((currentCommand == "nslookup") || currentCommand.hasPrefix("nslookup ")) {
                exitCommand = "\nexit"
            } else if (isVimRunning) {
                exitCommand = escape + "\n:xa" // save all and quit
            } else if ((currentCommand == "ssh") || currentCommand.hasPrefix("ssh ")) {
                exitCommand = "\nexit"
            } else if ((currentCommand == "sftp") || currentCommand.hasPrefix("sftp ")) {
                exitCommand = "\nquit"
            } else if ((currentCommand == "ed") || currentCommand.hasPrefix("ed ")) {
                exitCommand = "\n.\nwq" // Won't work if no filename provided. Then again, not much I can do.
            } else if ((currentCommand == "pico") || currentCommand.hasPrefix("pico ")) {
                exitCommand = "\u{0017}\u{0018}" // ^W ^X
            }
            if (exitCommand != "") {
                exitCommand += "\n"
                if let data = exitCommand.data(using: .utf8) {
                    ios_switchSession(self.shellContext?.bytes)
                    ios_setContext(self.shellContext?.bytes)
                    ios_setStreams(self.stdin_file, self.stdout_file, self.stdout_file)
                    if (stdin_file_input != nil) {
                        stdin_file_input?.write(data)
                        return
                    }
                }
            } else {
                // NSLog("Un-recognized command: \(currentCommand)")
                // send sigquit to the command:
                if (self.pid != 0) {
                    ios_killpid(self.pid, SIGQUIT)
                }
            }
            // TODO: restart the command (with the same context) when the session is reconnected.
            currentCommand = ""
        }
    }
    
    func overrideUserInterfaceStyle(style: UIUserInterfaceStyle) {
        DispatchQueue.main.async {
            self.window?.overrideUserInterfaceStyle = style // required on iPhones with iOS 26.
            self.overrideUserInterfaceStyle = style
            if UserDefaults.standard.string(forKey: "toolbar_color") != "screen", self.terminalView?.keyboardAppearance != .default {
                self.terminalView?.keyboardAppearance = .default
                self.terminalView?.reloadInputViews()
            }
        }
    }
    
    func setEnvironmentFGBG(foregroundColor: UIColor, backgroundColor: UIColor)  {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        backgroundColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let followsScreen = UserDefaults.standard.string(forKey: "toolbar_color") == "screen"
        let keyboardAppearance: UIKeyboardAppearance = followsScreen ? (luminance < 0.5 ? .dark : .light) : .default
        if self.terminalView?.keyboardAppearance != keyboardAppearance {
            self.terminalView?.keyboardAppearance = keyboardAppearance
            self.terminalView?.reloadInputViews()
        }
        // Are we in light mode or dark mode?
        // This could be improved now that we can be in a whole set of situations
        // If the user is running one window in light mode and one in dark mode,
        // it will be the same environment for both.
        // unless I make COLORFGBG a scene-dependent environment variable, like COLUMN and LINES.
        if (foregroundColor.getBrightness() > backgroundColor.getBrightness()) {
            // Dark mode
            setenv("COLORFGBG", "15;0", 1)
            if (UserDefaults.standard.string(forKey: "toolbar_color") == "screen") {
                overrideUserInterfaceStyle(style: .dark)
            }
        } else {
            // Light mode
            setenv("COLORFGBG", "0;15", 1)
            if (UserDefaults.standard.string(forKey: "toolbar_color") == "screen") {
                overrideUserInterfaceStyle(style: .light)
            }
        }
    }
    
    func activateLongPressForButtons() -> Bool {
        let arrowActions = ["up", "down", "left", "right", "up.down", "left.right", "up.down.left.right"]
        guard (leftButtonGroup + rightButtonGroup).contains(where: { arrowActions.contains(title($0) ?? "") }) else {
            return true
        }
        // Give it slight delay so the button views are actually present
        // Note: for some reasons, this doesn't work on iPad with external keyboards the first time the window is activated
        // (the gestures *are* added to the buttons, but the actions are not called when the user taps/long press)
        // It works fine after the first redisplay of the window.
        var returnValue = false
        // TODO: on iPads (with external keyboards), I need to repeat. On iPhones, presumably I don't.
        // TODO: maybe not repeat, but redo after each keyboard change?
        if (!useSystemToolbar) {
            for button in editorToolbar.items! {
                if PhoneKeyboardToolbar.isCustom,
                   !UIAccessibility.isVoiceOverRunning, combinedArrowDirections[title(button) ?? ""] != nil, let view = button.toolbarView {
                    attachPrecisionArrow(button, view: view); returnValue = true; continue
                }
                if (title(button) == "up") || (title(button) == "down") || (title(button) == "left") || (title(button) == "right")
                    || title(button) == "up.down" || title(button) == "left.right" || title(button) == "up.down.left.right" {
                    if let buttonView = button.toolbarView {
                        if PhoneKeyboardToolbar.isCustom, buttonView.gestureRecognizers?.contains(where: { $0.name == "arrow-hold" }) == true { returnValue = true; continue }
                        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(self.tapAction(_:)))
                        tapGesture.delegate = self
                        buttonView.addGestureRecognizer(tapGesture)
                        let longPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(self.longPressAction(_:)))
                        longPressGesture.name = "arrow-hold"
                        longPressGesture.minimumPressDuration = 0.15 // 0.05 is too low, 0.1 also not enough to separate long press from tap, 0.2 might be too much
                        longPressGesture.allowableMovement = 30 // 30 points
                        longPressGesture.delegate = self
                        buttonView.addGestureRecognizer(longPressGesture)
                        returnValue = true
                    }
                }
            }
        } else {
            NSLog("Scanning buttons for long press activateLongPressForButtons")
            if let leftButtonGroups = terminalView?.inputAssistantItem.leadingBarButtonGroups {
                for leftButtonGroup in leftButtonGroups {
                    for button in leftButtonGroup.barButtonItems {
                        if (title(button) == "up") || (title(button) == "down") || (title(button) == "left") || (title(button) == "right")
                            || title(button) == "up.down" || title(button) == "left.right" || title(button) == "up.down.left.right" {
                            if let buttonView = button.toolbarView {
                                if PhoneKeyboardToolbar.isCustom, buttonView.gestureRecognizers?.contains(where: { $0.name == "arrow-hold" }) == true { returnValue = true; continue }
                                let tapGesture = UITapGestureRecognizer(target: self, action: #selector(self.tapAction(_:)))
                                tapGesture.delegate = self
                                buttonView.addGestureRecognizer(tapGesture)
                                let longPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(self.longPressAction(_:)))
                                longPressGesture.name = "arrow-hold"
                                longPressGesture.minimumPressDuration = 0.15 // 0.1 seconds press
                                longPressGesture.allowableMovement = 30 // 30 points
                                longPressGesture.delegate = self
                                buttonView.addGestureRecognizer(longPressGesture)
                                returnValue = true
                            }
                        }
                    }
                }
            }
            if let rightButtonGroups = terminalView?.inputAssistantItem.trailingBarButtonGroups {
                for rightButtonGroup in rightButtonGroups {
                    for button in rightButtonGroup.barButtonItems {
                        if (title(button) == "up") || (title(button) == "down") || (title(button) == "left") || (title(button) == "right")
                            || title(button) == "up.down" || title(button) == "left.right" || title(button) == "up.down.left.right" {
                            if let buttonView = button.toolbarView {
                                if PhoneKeyboardToolbar.isCustom, buttonView.gestureRecognizers?.contains(where: { $0.name == "arrow-hold" }) == true { returnValue = true; continue }
                                if (!returnValue) {
                                    NSLog("activating long press for \(title(button)). view= \(buttonView)")
                                }
                                let tapGesture = UITapGestureRecognizer(target: self, action: #selector(self.tapAction(_:)))
                                tapGesture.delegate = self
                                buttonView.addGestureRecognizer(tapGesture)
                                let longPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(self.longPressAction(_:)))
                                longPressGesture.name = "arrow-hold"
                                longPressGesture.minimumPressDuration = 0.15 // 0.15 seconds press
                                longPressGesture.allowableMovement = 30 // 30 points
                                longPressGesture.delegate = self
                                buttonView.addGestureRecognizer(longPressGesture)
                                returnValue = true
                            }
                        }
                    }
                }
            }
        }
        return returnValue // did we activate the longpress action?
    }
    
    func activateLongPressForButtonsWithTimer() {
        // Give it slight delay so the button views are actually present
        // Note: for some reasons, this doesn't work on iPad with external keyboards the first time the window is activated
        // (the gestures *are* added to the buttons, but the actions are not called when the user taps/long press)
        // It works fine after the first redisplay of the window.
        if (sceneIsInForeground) {
            activateButtonsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [self]_ in
                NSLog("Launching the long press buttons timer. ")
                if activateLongPressForButtons() {
                    NSLog("Stopping the long press buttons timer. ")
                    activateButtonsTimer.invalidate()
                }
            }
        }
    }
    
    @available(iOS 26, *)
    func preferredWindowingControlStyle(for windowScene: UIWindowScene) -> UIWindowScene.WindowingControlStyle {
        return .minimal
    }
    
    func sceneDidBecomeActive(_ scene: UIScene) {
        // Called when the scene has moved from an inactive state to an active state.
        // Use this method to restart any tasks that were paused (or not yet started) when the scene was inactive.
        NSLog("sceneDidBecomeActive: \(self.persistentIdentifier).")
        (window?.rootViewController as? TerminalHostingController)?.updateSystemBarAppearance()
        let traitCollection = terminalView!.traitCollection
        // Set scene parameters (unless they were set before)
        let backgroundColor = terminalBackgroundColor ?? UIColor.systemBackground.resolvedColor(with: traitCollection)
        let foregroundColor = terminalForegroundColor ?? UIColor.placeholderText.resolvedColor(with: traitCollection)
        let cursorColor = terminalCursorColor ?? UIColor.link.resolvedColor(with: traitCollection)
        let fontSize = terminalFontSize ?? factoryFontSize
        let fontName = terminalFontName ?? factoryFontName
        let cursorShape = terminalCursorShape ?? factoryCursorShape
        let fontLigature = terminalFontLigature ?? factoryFontLigature
        // Force writing all config to term. Used when we changed many parameters.
        DispatchQueue.main.async { [self] in  // SwiftTerm changes to the UI must happen on the main thread
            terminalView?.tintColor = foregroundColor
            terminalView?.caretColor = cursorColor
            terminalView?.backgroundColor = backgroundColor
            terminalView?.inputAccessoryView?.backgroundColor = PhoneKeyboardToolbar.isCustom ? .clear : terminalBackgroundColor
            window?.rootViewController?.view.backgroundColor = terminalBackgroundColor ?? .systemBackground
            terminalView?.selectedTextBackgroundColor = cursorColor.makeTransparent()
            self.terminalView?.nativeForegroundColor = foregroundColor
            // This is also required otherwise we get light gray writing
            terminalView?.getTerminal().foregroundColor = foregroundColor.toSwiftTermColor()
            self.terminalView?.nativeBackgroundColor = backgroundColor
            terminalView?.getTerminal().backgroundColor = backgroundColor.toSwiftTermColor()
            terminalView?.getTerminal().cursorColor = cursorColor.toSwiftTermColor()
            self.terminalView?.setCursorStyle(shape: cursorShape.lowercased())
            NotificationCenter.default.post(name: .init("terminalThemeChanged"), object: self.terminalView)
        }
        // TODO: Ligatures are enabled by default on iOS, they're a property of NSAttributeString, not the font.
        NSLog("Enabling font: \(fontName)")
        if let terminalFont = TerminalFonts.font(named: fontName, size: CGFloat(fontSize)) ?? UIFont(name: factoryFontName, size: CGFloat(fontSize)) {
            NSLog("Enabling terminalFont: \(terminalFont)")
            terminalView?.font = terminalFont
            basicCharWidth = NSAttributedString(string: "m", attributes: [.font: terminalFont]).size().width
        }
        terminalView?.installColors(terminalTheme?.colors.dropFirst(3).map { UIColor(hexString: $0).toSwiftTermColor() } ?? SwiftTerm.Color.defaultInstalledColors)
        setEnvironmentFGBG(foregroundColor: foregroundColor, backgroundColor: backgroundColor)
        if showKeyboardAtStartup, window?.rootViewController?.presentedViewController == nil {
            if let termView = self.terminalView {
                if !termView.isFirstResponder {
                    _ = termView.becomeFirstResponder()
                }
            }
        }
        // Delay the long-press-gesture a little so that the buttons have a view:
        if (!activateButtonsTimer.isValid) {
            NSLog("activating the long press button timer, repets=true")
            activateLongPressForButtonsWithTimer()
        }
        // zoom gesture interferes with scroll gesture. Disabled for now.
        // let zoomGesture = UIPinchGestureRecognizer(target: self, action: #selector(zoomGestureHandler))
        // terminalView?.addGestureRecognizer(zoomGesture)
        let scrollGesture = UIPanGestureRecognizer(target: self, action: #selector(scrollGestureHandler))
        // We reserve the 3-fingers gesture for VoiceOver.
        scrollGesture.minimumNumberOfTouches = 2
        scrollGesture.maximumNumberOfTouches = 2
        terminalView?.addGestureRecognizer(scrollGesture)
        terminalView?.addGestureRecognizer(tmuxWheelGesture)
        activateVoiceOver(value: UIAccessibility.isVoiceOverRunning)
    }
    
    func sceneWillResignActive(_ scene: UIScene) {
        // Called when the scene will move from an active state to an inactive state.
        // This may occur due to temporary interruptions (ex. an incoming phone call).
        NSLog("sceneWillResignActive: \(self.persistentIdentifier).")
    }
    
    func sceneWillEnterForeground(_ scene: UIScene) {
        // Called as the scene transitions from the background to the foreground.
        // Use this method to undo the changes made on entering the background.
        // Reload the webAssembly interpreter (this will also check if the local server is still running):
        sceneIsInForeground = true
        startLocalWebServer {
            if (showWebView) {
                self.webView?.reloadFromOrigin()
            }
        }
        // Was this window created with a purpose?
        let userActivity = scene.userActivity
        // Do not restore if a command is already running.
        if (userActivity?.activityType == "AsheKube.app.a-Shell.ExecuteCommand") { return }
        if (userActivity?.activityType == "AsheKube.app.a-Shell.EditDocument") { return }
        if (userActivity?.activityType == "AsheKube.app.a-Shell.OpenDirectory") { return }
        // Otherwise, go for it:
        NSLog("sceneWillEnterForeground: \(self.persistentIdentifier). userActivity: \(userActivity)")
        if (!toolbarShouldBeShown || (hardwareKeyboardOnly && !hardwareToolbarOverride)) {
            self.terminalView!.inputAccessoryView = self.emptyToolbar
            self.webView!.addInputAccessoryView(toolbar: self.emptyToolbar)
        } else {
            generateToolbarButtons()
            if (useSystemToolbar) {
                self.terminalView!.inputAccessoryView = self.emptyToolbar
                self.terminalView?.inputAssistantItem.leadingBarButtonGroups = self.leftButtonGroups
                self.terminalView?.inputAssistantItem.trailingBarButtonGroups = self.rightButtonGroups
                self.webView?.inputAssistantItem.leadingBarButtonGroups = self.leftButtonGroups
                self.webView?.inputAssistantItem.trailingBarButtonGroups = self.rightButtonGroups
            } else {
                self.terminalView!.inputAccessoryView = self.editorToolbar
                self.webView?.addInputAccessoryView(toolbar: self.editorToolbar)
            }
            if #available(iOS 17, *) {
                NSLog("myToolbarTip status: \(myToolbarTip.status)")
                // As at launch: no toolbar tip for a user who has edited the toolbar.
                if (myToolbarTip.shouldDisplay && !hasToolbarDefinition) {
                    if (self.terminalView != nil) {
                        // TODO: re-check placement of tips
                        let controller = TipUIPopoverViewController(myToolbarTip, sourceItem: self.terminalView!)
                        controller.popoverPresentationController?.canOverlapSourceViewRect = true
                        let rootVC = self.window?.rootViewController
                        rootVC?.present(controller, animated: false)
                        if controller.presentingViewController != nil { self.toolbarTipController = controller }
                    }
                }
            }
        }
        // Re-enable video tracks when application enters foreground:
        // https://stackoverflow.com/questions/64055966/ios-14-play-audio-from-video-in-background/64753248#64753248
        // But only if picture-in-picture has not started
        if (!avControllerPiPEnabled) {
            if let tracks = avplayer?.currentItem?.tracks {
                for playerItemTrack in tracks
                {
                    if playerItemTrack.assetTrack!.hasMediaCharacteristic(AVMediaCharacteristic.visual)
                    {
                        // Re-enable the track.
                        playerItemTrack.isEnabled = true
                    }
                }
            }
        }
    }
    
    func sceneDidEnterBackground(_ scene: UIScene) {
        editorToolbar.closeSymbols()
        precisionArrowTimer?.invalidate(); precisionArrowDirection = nil
        // Called as the scene transitions from the foreground to the background.
        // Use this method to save data, release shared resources, and store enough scene-specific state information
        // to restore the scene back to its current state.
        NSLog("sceneDidEnterBackground: \(self.persistentIdentifier).")
        sceneIsInForeground = false
        scene.session.stateRestorationActivity = NSUserActivity(activityType: "AsheKube.app.a-Shell.TermSession")
        if (currentDirectory == "") {
            currentDirectory = FileManager().currentDirectoryPath
        }
        scene.session.stateRestorationActivity?.userInfo!["cwd"] = currentDirectory
        if (previousDirectory == "") {
            previousDirectory = FileManager().currentDirectoryPath
        }
        scene.session.stateRestorationActivity?.userInfo!["prev_wd"] = previousDirectory
        scene.session.stateRestorationActivity?.userInfo!["history"] = history
        // Store history and directories used in the UserDefaults (so new windows don't start with a blank state)
        UserDefaults.standard.set(history, forKey: "history")
        UserDefaults.standard.set(directoriesUsed, forKey: "directoriesUsed")
        if (terminalFontSize != nil) {
            scene.session.stateRestorationActivity?.userInfo!["fontSize"] = terminalFontSize
        }
        if (terminalFontName != nil) {
            scene.session.stateRestorationActivity?.userInfo!["fontName"] = terminalFontName
        }
        scene.session.stateRestorationActivity?.userInfo!["terminalTheme"] = terminalThemeName
        scene.session.stateRestorationActivity?.userInfo!["terminalPrompt"] = terminalPromptName
        scene.session.stateRestorationActivity?.userInfo!["terminalPromptDefault"] = UserDefaults.standard.string(forKey: "appliedTerminalPrompt") ?? "custom"
        scene.session.stateRestorationActivity?.userInfo!["terminalThemeDefault"] = UserDefaults.standard.string(forKey: "appliedTerminalTheme") ?? ""
        scene.session.stateRestorationActivity?.userInfo!["terminalFontDefault"] = TerminalFonts.savedName
        scene.session.stateRestorationActivity?.userInfo!["terminalFontSizeDefault"] = TerminalFonts.savedSize
        // Must store information in userinfo as String or Float, not UIColor.
        let colors = themeColorOverrides()
        // Empty values clear overrides recorded by earlier snapshots.
        if let color = colors.background, color != .systemBackground {
            scene.session.stateRestorationActivity?.userInfo!["backgroundColor"] = color.toHexString()
        } else {
            scene.session.stateRestorationActivity?.userInfo!["backgroundColor"] = ""
        }
        if let color = colors.foreground, color != .placeholderText {
            scene.session.stateRestorationActivity?.userInfo!["foregroundColor"] = color.toHexString()
        } else {
            scene.session.stateRestorationActivity?.userInfo!["foregroundColor"] = ""
        }
        if let color = colors.cursor, color != .link {
            scene.session.stateRestorationActivity?.userInfo!["cursorColor"] = color.toHexString()
        } else {
            scene.session.stateRestorationActivity?.userInfo!["cursorColor"] = ""
        }
        if (terminalCursorShape != nil) {
            scene.session.stateRestorationActivity?.userInfo!["cursorShape"] = terminalCursorShape!
        }
        if (terminalFontLigature != nil) {
            scene.session.stateRestorationActivity?.userInfo!["fontLigature"] = terminalFontLigature!
        }
        scene.session.stateRestorationActivity?.userInfo!["currentCommand"] = currentCommand
        if let checkpoint = InteractiveCommandRestoration.checkpointURL(for: scene.session.persistentIdentifier) {
#if NVIM_EMBEDDED
            interactiveCommandRestoration.save(to: checkpoint, runningCommand: currentCommand, workingDirectory: currentDirectory)
#else
            interactiveCommandRestoration.save(to: checkpoint, runningCommand: currentCommand)
#endif
        }
        // save the environment variables:
        var env = [String]()
        var currentPath: String = ""
        var i = 0
        while (environ[i] != nil) {
            if let varValue = environ[i] {
                let varValue2 = String(cString: varValue)
                env.append(varValue2)
                if (varValue2.hasPrefix("PATH=")) {
                    currentPath = varValue2
                }
            }
            i += 1
        }
        scene.session.stateRestorationActivity?.userInfo!["environ"] = env
        //
        if (currentPath.count > "PATH=".count) {
            currentPath.removeFirst("PATH=".count)
            // NSLog("Path: \(currentPath)")
            let components = currentPath.components(separatedBy: appDependentPath)
            // NSLog("Components of Path: \(components)")
            if (components.count > 0) {
                scene.session.stateRestorationActivity?.userInfo!["beforePath"] = components[0]
            }
            if (components.count > 1) {
                scene.session.stateRestorationActivity?.userInfo!["afterPath"] = components[1]
            }
        }
        
        // NSLog("storing currentCommand= \(currentCommand)")
        // Save all open editor windows
        // TODO: save context (Vim session)
        if (currentCommand != "") {
            // time to send an exit code to the command
            var saveCommand = ""
            // Recognize both the raw command and the command with arguments:
            if (isVimRunning) {
                // This might still fail in some cases. What is the minimal set of commands guaranteed to save all?
                // interrupt should work better than escape in theory but not in practice
                // also, how to remove the swp files? (except by quitting)
                saveCommand = escape + "\n:wa\n:SaveSession! " + scene.session.persistentIdentifier + "\n\n" // save all and create a Vim session
                scene.session.stateRestorationActivity?.userInfo!["currentCommand"] = "vim -S ~/Documents/.vim/sessions/" + scene.session.persistentIdentifier + ".vim" // restore command is modified
                // Don't store terminal content when vim is running.
                scene.session.stateRestorationActivity?.userInfo!["terminal"] = nil
            } else if ((currentCommand == "ed") || currentCommand.hasPrefix("ed ")) {
                saveCommand = "\n.\nw\n" // Won't work if no filename provided. Then again, not much I can do.
            } else if ((currentCommand == "dash") || currentCommand.hasPrefix("dash ")) {
                scene.session.stateRestorationActivity?.userInfo!["currentCommand"] = currentCommand // restore command is modified
            }
            if (saveCommand != "") {
                // NSLog("Sending save command: \(saveCommand)")
                if let data = saveCommand.data(using: .utf8) {
                    ios_switchSession(self.shellContext?.bytes)
                    ios_setContext(self.shellContext?.bytes);
                    ios_setStreams(self.stdin_file, self.stdout_file, self.stdout_file)
                    if (stdin_file_input != nil) {
                        stdin_file_input?.write(data)
                        return
                    }
                }
            }
        }
        // Get only the last 20000 characters of printedContent.
        // An iPad pro screen is 5000 characters, so this is 4 screens of content.
        if (windowPrintedContent != nil) {
            scene.session.stateRestorationActivity?.userInfo!["terminal"] = windowPrintedContent
            // print("saved terminalData:\n\(windowPrintedContent)\n--------")
        }
        // Keep sound going when going in background, by disabling video tracks:
        // https://stackoverflow.com/questions/64055966/ios-14-play-audio-from-video-in-background/64753248#64753248
        // But only if Picture-in-Picture has not started
        if (!avControllerPiPEnabled) {
            if let tracks = avplayer?.currentItem?.tracks {
                for playerItemTrack in tracks
                {
                    if playerItemTrack.assetTrack!.hasMediaCharacteristic(AVMediaCharacteristic.visual)
                    {
                        // Disable the track.
                        playerItemTrack.isEnabled = false
                    }
                }
            }
        }
    }
    
    // Called when the stdout file handle is written to
    private var dataBuffer = Data()
    
    func activateVoiceOver(value: Bool) {
        guard (terminalView != nil) else { return }
        // isAccessibilityElement = value
        isAccessibilityElement = false
        terminalView?.isAccessibilityElement = false 
        // accessibilityTraits.formUnion([.staticText, .causesPageTurn])
        // accessibilityTextualContext = .sourceCode
        // terminalView?.isAccessibilityElement = value
        // terminalView?.accessibilityTraits.formUnion([.staticText, .causesPageTurn])
        // terminalView?.accessibilityTextualContext = .sourceCode
        // terminalView?.accessibilityLabel = "Terminal"
    }
    
    func outputToTerminalView(string: String) {
        guard (terminalView != nil) else { return }
        // Only store what happens in the main buffer, not the alternate buffer
        if !self.terminalView!.isCurrentBufferAlternate {
            var shortString = string
            for controlCharacters in [escape + "[?47h", escape + "[?1047h", escape + "[?1049h"] {
                // if the string contains the switch to alternate buffer, only store characters up to that.
                if let alternateScreenRange = shortString.range(of: controlCharacters) {
                    shortString.removeSubrange(alternateScreenRange.lowerBound..<shortString.endIndex)
                    break // ? (unlikely that a string contains two of them, but do I want to risk it?)
                }
            }
            windowPrintedContent += shortString
            let characterCount = windowPrintedContent.count
            if (characterCount > 20000) {
                windowPrintedContent.removeFirst(characterCount - 20000)
            }
            // print("terminalData:\n\(windowPrintedContent)\n----------")
        }
        DispatchQueue.main.async {
            self.terminalView?.feed(text: string.replacingOccurrences(of:"\n", with: "\n\r")) // prints the string
            if let terminal = self.terminalView?.getTerminal() {
                NotificationCenter.default.post(name: Notification.Name("AShellTerminalOutput"), object: terminal)
            }
            // for "standard" commands (not Vim/less/NNN...) send the output to VoiceOver:
            // using a timer to accumulate content instead of reading each line separately:
            if (UIAccessibility.isVoiceOverRunning) {
                if !self.terminalView!.isCurrentBufferAlternate {
                    if (self.readContentTimer.isValid) {
                        // restart the timer each time we add new content
                        self.readContentTimer.invalidate()
                    }
                    self.readContentTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false, block: {_ in
                        if var newContent = self.terminalView?.getNewContent() {

                            if (newContent.count > 0) {
                                if (self.interactiveCommandRunning) && newContent.hasSuffix(self.lastKeyboardInput) {
                                    newContent.removeLast(self.lastKeyboardInput.count)
                                } else if (self.interactiveCommandRunning) && newContent.hasPrefix(self.lastKeyboardInput) {
                                    newContent.removeFirst(self.lastKeyboardInput.count)
                                }
                            }
                            self.terminalView?.saveCursorPosition()
                            self.lastKeyboardInput = ""
                            if let endOfLine = self.terminalView?.getNewContent() {
                                self.terminalView?.currentCommandVoiceOver = " insertion point " + endOfLine
                            } else {
                                self.terminalView?.currentCommandVoiceOver = " insertion point "
                            }
                            if (newContent.count > 0) {
                                UIAccessibility.post(notification: .announcement, argument: newContent)
                            }
                        }
                    })
                }
            }
        }
    }
    
    private func onStdoutButton(_ stdout: FileHandle) {
        if (!stdout_button_active) { return }
        let data = stdout.availableData
        guard (data.count > 0) else {
            return
        }
        if var string = String(data: data, encoding: String.Encoding.utf8) {
            // Remove all trailing \n\r (but keep those inside the string)
            if (string.contains(endOfTransmission)) {
                stdout_button_active = false
                string = string.replacingOccurrences(of: endOfTransmission, with: "")
            }
            while (string.hasSuffix("\n") || string.hasSuffix("\r")) {
                string.removeLast("\n".count)
            }
            if (terminalView != nil) && terminalView!.isFirstResponder {
                DispatchQueue.main.async {
                    self.terminalView?.send(txt: string)
                }
            } else if (webView?.url != nil) {
                // WebView:
                // Sanitize the output string to it can be sent to javascript:
                let parsedString = string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n\\r")
                DispatchQueue.main.async {
                    // This works with CodeMirror and ACE:
                    // document.execCommand("insertText", false, "This is a test");
                    self.webView?.evaluateJavaScript("document.execCommand(\"insertText\", false, \"" + parsedString + "\");") { (result, error) in
                        if let error = error {
                            NSLog("Error in onStdoutButton; offending line = \(parsedString), error = \(error)")
                            // print(error)
                        }
                        // if let result = result { print(result) }
                    }
                }
            }
        }
    }
    
    private func onStdout(_ stdout: FileHandle) {
        if (!stdout_active) { return }
        var data = stdout.availableData
        if (extraBytes != nil) {
            data = extraBytes! + data
            extraBytes = nil
        }
        guard (data.count > 0) else {
            return
        }
        if let string = String(data: data, encoding: .utf8) {
            // NSLog("UTF8 string: \(string)")
            outputToTerminalView(string: string)
            if (string.contains(endOfTransmission)) {
                // NSLog("Received ^D, stopping writing")
                stdout_active = false
            }
        } else {
            // Unable to convert to UTF8. Usually because the data block cuts in the middle of an UTF8 character.
            // We cut at the closest character, and store the end of the data block to append at the beginning
            // of the next block.
            // This might cause "combined" emojis to be split
            let max = data.count
            var conversionFound = false
            for i in 0...max-1 {
                if let string = String(data: data.prefix(max - i), encoding: .utf8) {
                    conversionFound = true
                    outputToTerminalView(string: string)
                    if (string.contains(endOfTransmission)) {
                        stdout_active = false
                    } else {
                        extraBytes = data.suffix(i)
                    }
                    break
                }
            }
            // With some commands (pdflatex), UTF8 decoding of the output didn't work.
            // In the tests, .isoLatin1 worked, .ascii didn't.
            // This selection of encodings covers all non-Unicode. Tested on iOS 16 and iOS 18.
            if (!conversionFound) {
                for encoding in [String.Encoding.isoLatin1, .isoLatin2, .iso2022JP, .japaneseEUC, .macOSRoman, .shiftJIS, .windowsCP1250, .nonLossyASCII, .ascii] {
                    if let string = String(data: data, encoding: encoding) {
                        conversionFound = true
                        outputToTerminalView(string: string)
                        if (string.contains(endOfTransmission)) {
                            stdout_active = false
                        }
                        break
                    }
                }
            }
            // Last resort solution: go through the data, byte by byte.
            // We lose multi-byte UTF8 decoding, but we won't have it anyway.
            if (!conversionFound) {
                // NSLog("Couldn't convert data in stdout using any encoding, resorting to raw decoding.");
                var outputString = ""
                data.forEach { character in
                    let characterEncoded = String(Character(UnicodeScalar(character)))
                    outputString += characterEncoded
                    if (characterEncoded == endOfTransmission) {
                        stdout_active = false
                    }
                }
                outputToTerminalView(string: outputString)
            }
        }
    }

}
    
extension SceneDelegate: AVPlayerViewControllerDelegate {
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { context in
            guard !context.isCancelled else { return }
            self.restorePlayerFocus?()
            self.restorePlayerFocus = nil
        }
    }

    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController){
        NSLog("playerViewControllerWillStartPictureInPicture")
        avControllerPiPEnabled = true
    }
    
    func playerViewControllerWillStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        NSLog("playerViewControllerWillStopPictureInPicture")
        avControllerPiPEnabled = false
    }
    
    func playerViewControllerRestoreUserInterfaceForPictureInPictureStop(_ playerViewController: AVPlayerViewController) async {
        NSLog("playerViewControllerRestoreUserInterfaceForPictureInPictureStop")
    }
    
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        present(playerViewController, animated: false) {
            completionHandler(true)
        }
    }
}


extension SceneDelegate: WKUIDelegate {
    
    // Javascript alert dialog boxes:
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        
        let arguments = message.components(separatedBy: "\n")
        if (arguments.count == 0) { return }
        let title = arguments[0]
        var messageMinusTitle = message
        messageMinusTitle.removeFirst(title.count)
                
        let alertController = UIAlertController(title: title, message: messageMinusTitle, preferredStyle: .alert)
        alertController.addAction(UIAlertAction(title: "OK", style: .default, handler: { (action) in
            completionHandler()
        }))
        
        if let presenter = alertController.popoverPresentationController {
            presenter.sourceView = self.view
        }
        
        let rootVC = self.window?.rootViewController
        rootVC?.present(alertController, animated: false, completion: nil)
    }
    
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Is this queue necessary?
        // commandQueue.async {
            let cred = URLCredential(trust: challenge.protectionSpace.serverTrust!)
            completionHandler(.useCredential, cred)
        // }
    }
    
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let arguments = message.components(separatedBy: "\n")
        let title = arguments[0]
        var message = ""
        var cancel = "Cancel"
        var confirm = "OK"

        if (arguments.count > 1) {
            message = arguments[1]
        }
        let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
        
        if (arguments.count > 2) {
            cancel = arguments[2]
        }
        alertController.addAction(UIAlertAction(title: cancel, style: .cancel, handler: { (action) in
            completionHandler(false)
        }))
        
        if (arguments.count > 3) {
            confirm = arguments[3]
            if (confirm.hasPrefix("btn-danger")) {
                confirm.removeFirst("btn-danger".count)
                alertController.addAction(UIAlertAction(title: confirm, style: .destructive, handler: { (action) in
                    completionHandler(true)
            }))
            } else {
                alertController.addAction(UIAlertAction(title: confirm, style: .default, handler: { (action) in
                    completionHandler(true)
                }))
            }
        }
                
        if let presenter = alertController.popoverPresentationController {
            presenter.sourceView = self.view
        }
        
        let rootVC = self.window?.rootViewController
        rootVC?.present(alertController, animated: false, completion: nil)
    }
    
    func fileDescriptor(input: String) -> Int32? {
        guard let fd = Int32(input) else {
            return nil
        }
        // NSLog("fileDescriptor: input \(input) fd= \(fd)")
        if (fd == 0) {
            if (thread_stdin_copy != nil) {
                let f = fileno(thread_stdin_copy)
                // NSLog("fileDescriptor: f= \(f)")
                if (f >= 0) {
                    return f
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        if (fd == 1) {
            if (thread_stdout_copy != nil) {
                let f = fileno(thread_stdout_copy)
                // NSLog("fileDescriptor: f= \(f) thread_stdout_copy= \(thread_stdout_copy)")
                if (f >= 0) {
                    return f
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        if (fd == 2) {
            if (thread_stderr_copy != nil) {
                let f = fileno(thread_stderr_copy)
                if (f >= 0) {
                    return f
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        return fd
    }
    
    private struct WebAssemblyProcessRequest: Decodable {
        let op: String
        let path: String?
        let argv: [String]?
        let env: [String]?
        let searchPath: Bool?
        let child: pid_t?
        let streams: [Int32]?
        let fd: Int32?
        let length: Int?
        let data: String?
        let operation: Int32?
        let value: Int32?
    }

    private func webAssemblyProcessError(_ error: Int32) -> String {
        let wasi: Int
        switch error {
        case E2BIG: wasi = 1
        case EACCES: wasi = 2
        case EAGAIN: wasi = 6
        case EBADF: wasi = 8
        case ECHILD: wasi = 12
        case EEXIST: wasi = 20
        case EFAULT: wasi = 21
        case EINTR: wasi = 27
        case EINVAL: wasi = 28
        case EISDIR: wasi = 31
        case ELOOP: wasi = 32
        case EMFILE: wasi = 33
        case ENAMETOOLONG: wasi = 37
        case ENFILE: wasi = 41
        case ENOENT: wasi = 44
        case ENOEXEC: wasi = 45
        case ENOMEM: wasi = 48
        case ENOSPC: wasi = 51
        case ENOSYS: wasi = 52
        case ENOTDIR: wasi = 54
        case ENOTSUP: wasi = 58
        case ENOTTY: wasi = 59
        case EPERM: wasi = 63
        case EPIPE: wasi = 64
        case ESRCH: wasi = 71
        case ETIMEDOUT: wasi = 73
        default: wasi = 29
        }
        return "-\(wasi) 0"
    }

    private func discardWebAssemblyChildren() {
        webAssemblyProcessGeneration &+= 1
        webAssemblyProcessDirectory = nil
        #if HERDR_EMBEDDED
        webAssemblyTerminalBroker = nil
        #endif
        for fd in webAssemblyPipeHandles.values { _ = close(fd) }
        webAssemblyPipeHandles.removeAll()
        let pipeReply = webAssemblyPipeReply
        webAssemblyPipeReply = nil
        pipeReply?(webAssemblyProcessError(EINTR))
        let children = webAssemblyChildren
        webAssemblyChildren.removeAll()
        retireWebAssemblyChildren(children)
    }

    private func retireWebAssemblyChildren(_ children: Set<pid_t>) {
        for child in children {
            DispatchQueue.global().async {
                var status: Int32 = 0
                // A failed reap can mean the runtime already invalidated this PID.
                guard ashellWaitWorker(child, &status, WNOHANG) == 0 else { return }
                let error = ios_killpid(child, SIGKILL)
                if error != 0 && error != ESRCH {
                    NSLog("wasm: could not cancel worker PID %d (error %d); waiting for exit", child, error)
                }
                _ = ashellWaitWorker(child, &status, 0)
            }
        }
    }

    private func keepWebAssemblyPipeHandle(_ fd: Int32) -> Int32 {
        let handle = webAssemblyNextPipeHandle
        webAssemblyNextPipeHandle += 1
        webAssemblyPipeHandles[handle] = fd
        return handle
    }

    #if HERDR_EMBEDDED
    private func webAssemblyTerminal(_ request: WebAssemblyProcessRequest, reply: @escaping (String?) -> Void) {
        guard let operation = request.operation, (0...3).contains(operation), let value = request.value else {
            return reply(webAssemblyProcessError(EINVAL))
        }
        // Do not let the message name an arbitrary host descriptor.
        guard let handle = request.fd,
              let fd = (0...2).contains(handle) ? fileDescriptor(input: String(handle)) : webAssemblyPipeHandles[handle] else {
            return reply(webAssemblyProcessError(EBADF))
        }
        if operation == AShellTTYGetAttributes {
            var data = Data(count: Int(ASHELL_TERMIOS_SIZE))
            let result = data.withUnsafeMutableBytes { ashell_terminal_attributes(fd, operation, value, $0.baseAddress, nil) }
            return reply(result == 0 ? "0 0 \(data.base64EncodedString())" : webAssemblyProcessError(-result))
        }
        if operation == AShellTTYSetAttributes {
            guard let encoded = request.data, encoded.utf8.count <= 60,
                  let data = Data(base64Encoded: encoded), data.count == ASHELL_TERMIOS_SIZE else {
                return reply(webAssemblyProcessError(EINVAL))
            }
            if value == TCSANOW {
                var attributes = data
                let result = attributes.withUnsafeMutableBytes {
                    ashell_terminal_attributes(fd, operation, value, $0.baseAddress, nil)
                }
                return reply(result == 0 ? "0 0" : webAssemblyProcessError(-result))
            }
            guard value == TCSADRAIN || value == TCSAFLUSH else { return reply(webAssemblyProcessError(EINVAL)) }
            // A retired drain can still wait for output, but cannot mutate the
            // terminal. Reject later drains until it releases its descriptor.
            guard !webAssemblyTerminalDraining, webAssemblyPipeReply == nil else {
                return reply(webAssemblyProcessError(EAGAIN))
            }
            var current = Data(count: Int(ASHELL_TERMIOS_SIZE))
            let validation = current.withUnsafeMutableBytes {
                ashell_terminal_attributes(fd, Int32(AShellTTYGetAttributes), 0, $0.baseAddress, nil)
            }
            guard validation == 0 else { return reply(webAssemblyProcessError(-validation)) }
            let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { return reply(webAssemblyProcessError(errno)) }
            let generation = webAssemblyProcessGeneration
            webAssemblyPipeReply = reply
            webAssemblyTerminalDraining = true
            DispatchQueue.global(qos: .userInitiated).async {
                let error = tcdrain(copy) == 0 ? 0 : errno
                DispatchQueue.main.async {
                    defer { close(copy) }
                    self.webAssemblyTerminalDraining = false
                    guard generation == self.webAssemblyProcessGeneration, let reply = self.webAssemblyPipeReply else { return }
                    self.webAssemblyPipeReply = nil
                    guard error == 0 else { return reply(self.webAssemblyProcessError(error)) }
                    // Teardown and terminal mutation are serialized on main.
                    var attributes = data
                    let result = attributes.withUnsafeMutableBytes {
                        ashell_terminal_set_drained(copy, value, $0.baseAddress)
                    }
                    reply(result == 0 ? "0 0" : self.webAssemblyProcessError(-result))
                }
            }
            return
        }
        var device: UInt64 = 0
        let result = ashell_terminal_attributes(fd, operation, value, nil, &device)
        guard result == 0 else { return reply(webAssemblyProcessError(-result)) }
        let broker = webAssemblyTerminalBroker ?? ashell_spawn_broker()
        webAssemblyTerminalBroker = broker
        broker.foregroundGroupV1(operation, device: device, group: value) { result in
            reply(result >= 0 ? "0 \(result)" : self.webAssemblyProcessError(-result))
        }
    }
    #endif

    private func webAssemblyPipeIO(_ request: WebAssemblyProcessRequest, reply: @escaping (String?) -> Void) {
        guard webAssemblyPipeReply == nil else { return reply(webAssemblyProcessError(EAGAIN)) }
        guard let handle = request.fd, let source = webAssemblyPipeHandles[handle] else {
            return reply(webAssemblyProcessError(EBADF))
        }
        let length: Int
        let bytes: Data?
        if request.op == "write" {
            guard let encoded = request.data,
                  encoded.utf8.count <= ((Self.webAssemblyPipeIOSize + 2) / 3) * 4,
                  let decoded = Data(base64Encoded: encoded), decoded.count <= Self.webAssemblyPipeIOSize else {
                return reply(webAssemblyProcessError(EINVAL))
            }
            bytes = decoded
            length = decoded.count
        } else {
            guard let count = request.length, (0...Self.webAssemblyPipeIOSize).contains(count) else {
                return reply(webAssemblyProcessError(EINVAL))
            }
            bytes = nil
            length = count
        }
        guard length > 0 else { return reply("0 0") }
        let fd = fcntl(source, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { return reply(webAssemblyProcessError(errno)) }
        let generation = webAssemblyProcessGeneration
        webAssemblyPipeReply = reply
        // The syscall owns this duplicate. Teardown closes the other endpoints
        // and retires child workers. Blocked I/O ends when its peers close.
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Int
            var output = Data()
            if let bytes {
                result = bytes.withUnsafeBytes { write(fd, $0.baseAddress, length) }
            } else {
                output = Data(count: length)
                result = output.withUnsafeMutableBytes { read(fd, $0.baseAddress, length) }
            }
            let error = errno
            _ = close(fd)
            let encoded = bytes == nil && result > 0 ? output.prefix(result).base64EncodedString() : nil
            DispatchQueue.main.async {
                guard generation == self.webAssemblyProcessGeneration, let reply = self.webAssemblyPipeReply else { return }
                self.webAssemblyPipeReply = nil
                guard result >= 0 else { return reply(self.webAssemblyProcessError(error)) }
                reply("0 \(result)" + (encoded.map { " \($0)" } ?? ""))
            }
        }
    }

    private func webAssemblyProcess(_ payload: Substring, reply: @escaping (String?) -> Void) {
        guard executeWebAssemblyCommandsRunning, webAssemblyTimer.isValid,
              let directory = webAssemblyProcessDirectory else {
            return reply(webAssemblyProcessError(EINVAL))
        }
        guard payload.utf8.count <= 256 * 1024 else { return reply(webAssemblyProcessError(E2BIG)) }
        guard let request = try? JSONDecoder().decode(WebAssemblyProcessRequest.self, from: Data(payload.utf8)) else {
            return reply(webAssemblyProcessError(EINVAL))
        }
        switch request.op {
        case "tty":
            #if HERDR_EMBEDDED
            return webAssemblyTerminal(request, reply: reply)
            #else
            return reply(webAssemblyProcessError(ENOTSUP))
            #endif
        case "pipe":
            guard webAssemblyPipeHandles.count <= Self.webAssemblyPipeLimit - 2,
                  webAssemblyNextPipeHandle <= Int32.max - 2 else { return reply(webAssemblyProcessError(EMFILE)) }
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { return reply(webAssemblyProcessError(errno)) }
            guard fds.allSatisfy({ fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }), fcntl(fds[1], F_SETNOSIGPIPE, 1) == 0 else {
                let error = errno
                fds.forEach { _ = close($0) }
                return reply(webAssemblyProcessError(error))
            }
            let reader = keepWebAssemblyPipeHandle(fds[0])
            let writer = keepWebAssemblyPipeHandle(fds[1])
            return reply("0 \(reader) \(writer)")
        case "dup":
            guard let handle = request.fd, let source = webAssemblyPipeHandles[handle] else {
                return reply(webAssemblyProcessError(EBADF))
            }
            guard webAssemblyPipeHandles.count < Self.webAssemblyPipeLimit,
                  webAssemblyNextPipeHandle < Int32.max else { return reply(webAssemblyProcessError(EMFILE)) }
            let fd = fcntl(source, F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { return reply(webAssemblyProcessError(errno)) }
            return reply("0 \(keepWebAssemblyPipeHandle(fd))")
        case "close":
            guard let handle = request.fd, let fd = webAssemblyPipeHandles.removeValue(forKey: handle) else {
                return reply(webAssemblyProcessError(EBADF))
            }
            return reply(close(fd) == 0 ? "0 0" : webAssemblyProcessError(errno))
        case "read", "write":
            return webAssemblyPipeIO(request, reply: reply)
        default: break
        }
        if request.op == "wait" {
            guard let child = request.child, child == -1 || webAssemblyChildren.contains(child) else {
                return reply(webAssemblyProcessError(ECHILD))
            }
            let candidates = child == -1 ? webAssemblyChildren : [child]
            guard !candidates.isEmpty else { return reply(webAssemblyProcessError(ECHILD)) }
            for candidate in candidates {
                var status: Int32 = 0
                let result = ashellWaitWorker(candidate, &status, WNOHANG)
                if result < 0 {
                    let error = errno
                    if error == ECHILD || error == ESRCH {
                        webAssemblyChildren.remove(candidate)
                        if child == -1 { continue }
                    }
                    return reply(webAssemblyProcessError(error))
                }
                if result > 0 {
                    webAssemblyChildren.remove(candidate)
                    return reply("\(result) \(status)")
                }
            }
            return reply(webAssemblyChildren.isEmpty ? webAssemblyProcessError(ECHILD) : "0 0")
        }

        guard request.op == "spawn", let path = request.path, !path.isEmpty,
              let argv = request.argv, !argv.isEmpty, let env = request.env,
              let searchPath = request.searchPath,
              argv.count <= 4096, env.count <= 4096,
              !path.utf8.contains(0), !argv.contains(where: { $0.utf8.contains(0) }),
              env.allSatisfy({ !$0.utf8.contains(0) && !$0.hasPrefix("=") && $0.contains("=") }) else {
            return reply(webAssemblyProcessError(EINVAL))
        }
        // The current broker carries a command line, not an independent argv[0].
        guard argv[0].utf8.elementsEqual(path.utf8), searchPath || path.contains("/") else {
            return reply(webAssemblyProcessError(ENOTSUP))
        }
        guard let input = thread_stdin_copy, let output = thread_stdout_copy, let error = thread_stderr_copy else {
            return reply(webAssemblyProcessError(EBADF))
        }
        let inherited = [fileno(input), fileno(output), fileno(error)]
        let streams = request.streams ?? [0, 1, 2]
        guard streams.count == 3 else { return reply(webAssemblyProcessError(EINVAL)) }
        var descriptors: [Int32] = []
        for handle in streams {
            let source = (0...2).contains(handle) ? inherited[Int(handle)] : webAssemblyPipeHandles[handle] ?? -1
            let fd = fcntl(source, F_DUPFD_CLOEXEC, 0)
            if fd < 0 {
                let error = errno
                descriptors.forEach { _ = close($0) }
                return reply(webAssemblyProcessError(error))
            }
            descriptors.append(fd)
        }

        let generation = webAssemblyProcessGeneration
        // Admission uses a MainActor ExtensionKit pool. The synchronous C call must not run there.
        DispatchQueue.global(qos: .userInitiated).async { [descriptors] in
            let (error, child) = Self.admitWebAssemblyChild(path: path, directory: directory, argv: argv, env: env, fds: descriptors)
            DispatchQueue.main.async {
                guard generation == self.webAssemblyProcessGeneration else {
                    if error == 0 { self.retireWebAssemblyChildren([child]) }
                    return reply(self.webAssemblyProcessError(EINTR))
                }
                guard error == 0 else { return reply(self.webAssemblyProcessError(error)) }
                self.webAssemblyChildren.insert(child)
                reply("0 \(child)")
            }
        }
    }

    private nonisolated static func admitWebAssemblyChild(
        path: String, directory: String, argv: [String], env: [String], fds: [Int32]
    ) -> (error: Int32, child: pid_t) {
        var streams: [UnsafeMutablePointer<FILE>] = []
        defer {
            streams.forEach { _ = fclose($0) }
            fds.dropFirst(streams.count).forEach { _ = close($0) }
        }
        for (index, fd) in fds.enumerated() {
            guard let stream = fdopen(fd, index == 0 ? "rb" : "wb") else { return (errno, 0) }
            streams.append(stream)
        }
        let args = argv.map { strdup($0) }
        let environment = env.map { strdup($0) }
        defer {
            args.forEach { free($0) }
            environment.forEach { free($0) }
        }
        guard !args.contains(nil), !environment.contains(nil) else { return (ENOMEM, 0) }

        let original = (thread_stdin, thread_stdout, thread_stderr)
        (thread_stdin, thread_stdout, thread_stderr) = (streams[0], streams[1], streams[2])
        defer { (thread_stdin, thread_stdout, thread_stderr) = original }

        var child: pid_t = 0
        let result = (args + [nil]).withUnsafeBufferPointer { args in
            (environment + [nil]).withUnsafeBufferPointer { environment in
                ashellSpawnWorkerWithDirectory(&child, path, directory, args.baseAddress, environment.baseAddress)
            }
        }
        return (result, child)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let processPrefix = "ashell-process\n"
        if prompt.hasPrefix(processPrefix) {
            guard webView === self.webView, frame.isMainFrame, frame.request.url == LocalServerPorts.wasmURL else {
                completionHandler(webAssemblyProcessError(EACCES))
                return
            }
            webAssemblyProcess(prompt.dropFirst(processPrefix.count), reply: completionHandler)
            return
        }
        // communication with libc from webAssembly:
        let arguments = prompt.components(separatedBy: "\n")
        // NSLog("prompt: \(prompt)")
        // NSLog("thread_stdin_copy: \(thread_stdin_copy)")
        // NSLog("thread_stdout_copy: \(thread_stdout_copy)")
        let title = arguments[0]
        if (title == "libc") {
            if (arguments[1] != "read") && (arguments[1] != "write") {
                NSLog("prompt: \(prompt.replacingOccurrences(of: "\n", with: " "))")
            }
            // Make sure we are on the right iOS session. This resets the current working directory.
            ios_switchSession(self.shellContext?.bytes)
            ios_setContext(self.shellContext?.bytes);
            if (arguments[1] == "open") {
                // NSLog("opening file: \(arguments[2])")
                let rights = Int32(arguments[3]) ?? 577;
                var returnValue:Int32 = 0
                var fileName = arguments[2]
                // sometimes, wasm removes the leading "/":
                if (!FileManager().fileExists(atPath: fileName)) {
                    if (arguments[2].hasPrefix("var/mobile/Containers") ||
                        arguments[2].hasPrefix("var/mobile/Library") ||
                        arguments[2].hasPrefix("private/var/mobile/Containers") ||
                        arguments[2].hasPrefix("private/var/mobile/Library") ||
                        arguments[2].hasPrefix("dev")) {
                        fileName = "/" + arguments[2]
                    }
                }
                if (rights & O_CREAT != 0) {
                    returnValue = open(fileName, rights, 0o644)
                } else {
                    returnValue = open(fileName, rights)
                }
                if (returnValue == -1) {
                    completionHandler("\(-errno)")
                    errno = 0
                } else {
                    completionHandler("\(returnValue)")
                }
                return
            } else if (arguments[1] == "close") {
                var returnValue:Int32 = -1
                if let fd = fileDescriptor(input: arguments[2]) {
                    if (((thread_stdin_copy != nil) && (fd == fileno(thread_stdin_copy))) ||
                        ((thread_stdout_copy != nil) && (fd == fileno(thread_stdout_copy))) ||
                        ((thread_stderr_copy != nil) && (fd == fileno(thread_stderr_copy)))) {
                        // don't close stdin/stdout/stderr
                        returnValue = 0
                    } else {
                        returnValue = close(fd)
                    }
                    if (returnValue == -1) {
                        completionHandler("\(-errno)")
                        errno = 0
                    } else {
                        completionHandler("\(returnValue)")
                    }
                    return
                }
                completionHandler("\(-EBADF)") // invalid file descriptor
                return
            } else if (arguments[1] == "write") {
                var returnValue = Int(-EBADF); // Number of bytes written
                if let fd = fileDescriptor(input: arguments[2]) {
                    // arguments[3] == "84,104,105,115,32,116,101,120,116,32,103,111,101,115,32,116,111,32,115,116,100,111,117,116,10"
                    // arguments[4] == nb bytes
                    // arguments[5] == offset
                    returnValue = 0; // valid file descriptor, maybe nothing to write
                    // Do we have something to write?
                    if (arguments.count >= 6) && (arguments[3].count > 0) {
                        let values = arguments[3].components(separatedBy:",")
                        var data = Data.init()
                        if let numValues = Int(arguments[4]) {
                            if (numValues > 0) {
                                let offset = UInt64(arguments[5]) ?? 0
                                for c in 0...numValues-1 {
                                    if let value = UInt8(values[c]) {
                                        data.append(contentsOf: [value])
                                    }
                                }
                                // NSLog("writing to fd \(fd): \(String(decoding: data, as: UTF8.self)) ")
                                // NSLog("writing to fd \(fd): \(data.count) bytes.")
                                // let returnValue = write(fd, data, numValues)
                                let file = FileHandle(fileDescriptor: fd)
                                do {
                                    // stdout and stderr write at the descriptor's current position, so they stay in order with 2>&1.
                                    if arguments[2] != "1" && arguments[2] != "2" {
                                        try file.seek(toOffset: offset)
                                    }
                                }
                                catch {
                                    let error = error as NSError
                                    //  Objects that are not capable of seeking always write from the current position (man page of read)
                                    /*
                                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                                        NSLog("Underlying error in seek for write: \(underlyingError)")
                                    }
                                    // printf write to stdout with offset == 0, which cause an error.
                                    if (fd != fileno(stdout_file)) {
                                        let error = error as NSError
                                        //  Objects that are not capable of seeking always read from the current position (man page of read)
                                        if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                                            completionHandler("\(-underlyingError.code)")
                                        } else {
                                            completionHandler("\(-error.code)")
                                        }
                                        return
                                    }
 */
                                }
                                file.write(data)
                                // NSLog("wrote \(String(decoding: data, as: UTF8.self)) to fd \(fd)")
                                returnValue = numValues
                            }
                        }
                    }
                }
                completionHandler("\(returnValue)")
                return
            } else if (arguments[1] == "read") {
                var data: Data?
                if let numValues = Int(arguments[3]) {
                    // arguments[3] = length
                    // arguments[4] = offset
                    // arguments[5] = tty input
                    // let values = arguments[3].components(separatedBy:",")
                    let offset = UInt64(arguments[4]) ?? 0
                    let isTTY = Int(arguments[5]) ?? 0
                    if (isTTY != 0) && (arguments[2] == "0") {
                        // Reading from stdin is delicate, we must avoid blocking the UI.
                        var inputString = stdinString;
                        if (inputString.count > numValues) {
                            inputString = String(stdinString.prefix(numValues))
                            stdinString.removeFirst(numValues)
                        } else {
                            stdinString = ""
                        }
                        // Dealing with control-D in input stream
                        if (inputString.hasPrefix(endOfTransmission)) {
                            completionHandler("\(-255)") // Mapped to EOF internally
                            return
                        } else if (inputString.contains(endOfTransmission)) {
                            // cut before EOF, rest of input string goes back to stdin
                            let components = inputString.components(separatedBy: endOfTransmission)
                            var sendBackToInput = inputString
                            sendBackToInput.removeFirst(components[0].count + 1)
                            stdinString = sendBackToInput + stdinString
                            inputString = components[0]
                        }
                        NSLog("sending back (Wasm): \(inputString)")
                        var utf8str = inputString.data(using: .utf8)
                        if (utf8str == nil) {
                            utf8str = inputString.data(using: .ascii)
                        }
                        if utf8str == nil {
                            completionHandler("")
                        } else {
                            completionHandler("\(utf8str!.base64EncodedString(options: Data.Base64EncodingOptions(rawValue: 0)))")
                        }
                        return
                    } else if let fd = fileDescriptor(input: arguments[2]) {
                        let file = FileHandle(fileDescriptor: fd)
                        do {
                            try file.seek(toOffset: offset)
                        }
                        catch {
                            let error = error as NSError
                            //  Objects that are not capable of seeking always read from the current position (man page of read)
                            /*
                            if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                                NSLog("Underlying error in seek: \(underlyingError)")
                            } */
                        }
                        do {
                            // check if there are numValues available in file?
                            // check if file is still open?
                            try data = file.read(upToCount: numValues)
                        }
                        catch {
                        }
                    } else {
                        completionHandler("\(-EBADF)") // Invalid file descriptor
                        return
                    }
                }
                if (data != nil) {
                    // NSLog("libc/read, sending string with \(data!.base64EncodedString().count) bytes")
                    completionHandler("\(data!.base64EncodedString())")
                } else {
                    // NSLog("libc_read: Sending nil string")
                    completionHandler("") // Did not read anything
                }
                return
            } else if (arguments[1] == "fstat") {
                if let fd = fileDescriptor(input: arguments[2]) {
                    let buf = stat.init()
                    let pbuf = UnsafeMutablePointer<stat>.allocate(capacity: 1)
                    pbuf.initialize(to: buf)
                    let returnValue = fstat(fd, pbuf)
                    if (returnValue == 0) {
                        completionHandler("\(pbuf.pointee)")
                    } else {
                        completionHandler("\(-errno)")
                        errno = 0
                    }
                    return
                }
                completionHandler("\(-EBADF)") // Invalid file descriptor
                return
            } else if (arguments[1] == "stat") {
                let buf = stat.init()
                let pbuf = UnsafeMutablePointer<stat>.allocate(capacity: 1)
                pbuf.initialize(to: buf)
                // NSLog("stat: " + arguments[2] + " " + arguments[3])
                var returnValue: Int32 = 0
                var fileName = arguments[2]
                // sometimes, wasm removes the leading "/":
                if (!FileManager().fileExists(atPath: fileName)) {
                    if (arguments[2].hasPrefix("var/mobile/Containers") ||
                        arguments[2].hasPrefix("var/mobile/Library") ||
                        arguments[2].hasPrefix("private/var/mobile/Containers") ||
                        arguments[2].hasPrefix("private/var/mobile/Library")) {
                        fileName = "/" + arguments[2]
                    }
                }
                if (arguments[3] == "0") { // SYMLINK_NOFOLLOW
                    returnValue = lstat(fileName.utf8CString, pbuf)
                } else {
                    returnValue = stat(fileName.utf8CString, pbuf)
                }
                if (returnValue == 0) {
                    NSLog("Mode: \(arguments[2]) = \(pbuf.pointee.st_mode) stat= \(pbuf.pointee)")
                    completionHandler("\(pbuf.pointee)")
                } else {
                    NSLog("Error: \(arguments[2]) = " + String(cString: strerror(errno)))
                    completionHandler("\(-errno)")
                    errno = 0
                }
                return
            } else if (arguments[1] == "readdir") {
                do {
                    // Much more compact code than using readdir.
                    let items = try FileManager().contentsOfDirectory(atPath: arguments[2])
                    var returnString = ""
                    for item in items {
                        returnString = returnString + item + "\n"
                    }
                    // NSLog("readdir worked on \(arguments[2]), returned: \(returnString.count) bytes")
                    completionHandler(returnString.data(using: .utf8)?.base64EncodedString())
                }
                catch {
                    let error = (error as NSError)
                    //  NSLog("readdir failed, returned: \(error)")
                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                        // NSLog("underlying error: \(underlyingError)")
                        completionHandler("\(-underlyingError.code)")
                    } else {
                        completionHandler("\(-error.code)")
                    }
                }
                return
            } else if (arguments[1] == "mkdir") {
                var fileName = arguments[2]
                // sometimes, wasm removes the leading "/":
                if (!FileManager().fileExists(atPath: fileName)) {
                    if (arguments[2].hasPrefix("var/mobile/Containers") ||
                        arguments[2].hasPrefix("var/mobile/Library") ||
                        arguments[2].hasPrefix("private/var/mobile/Containers") ||
                        arguments[2].hasPrefix("private/var/mobile/Library")) {
                        fileName = "/" + arguments[2]
                    }
                }
                do {
                    try FileManager().createDirectory(atPath: fileName, withIntermediateDirectories: true)
                    completionHandler("0")
                }
                catch {
                    let error = (error as NSError)
                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                        completionHandler("\(-underlyingError.code)")
                    } else {
                        completionHandler("\(-error.code)")
                    }
                }
                return
            } else if (arguments[1] == "rmdir") {
                do {
                    let path = arguments[2]
                    let contentsOfDirectory = try FileManager().contentsOfDirectory(atPath: path)
                    if (contentsOfDirectory.isEmpty) {
                        try FileManager().removeItem(atPath: path)
                        completionHandler("0")
                    } else {
                        completionHandler("\(-ENOTEMPTY)")
                    }
                }
                catch {
                    let error = (error as NSError)
                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                        completionHandler("\(-underlyingError.code)")
                    } else {
                        completionHandler("\(-error.code)")
                    }
                }
                return
            } else if (arguments[1] == "rename") {
                do {
                    if (FileManager().fileExists(atPath: arguments[3])) {
                        do {
                            try FileManager().removeItem(atPath: arguments[3])
                        }
                        catch {
                        }
                    }
                    if (FileManager().fileExists(atPath: arguments[2])) {
                        try FileManager().moveItem(atPath:arguments[2], toPath: arguments[3])
                    } else {
                        try FileManager().moveItem(atPath: "/" + arguments[2], toPath: arguments[3])
                    }
                    completionHandler("0")
                }
                catch {
                    let error = (error as NSError)
                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                        completionHandler("\(-underlyingError.code)")
                    } else {
                        completionHandler("\(-error.code)")
                    }
                }
                return
            }  else if (arguments[1] == "link") {
                do {
                    try FileManager().linkItem(atPath:arguments[2], toPath: arguments[3])
                    completionHandler("0")
                }
                catch {
                    let error = (error as NSError)
                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                        completionHandler("\(-underlyingError.code)")
                    } else {
                        completionHandler("\(-error.code)")
                    }
                }
                return
            } else if (arguments[1] == "symlink") {
                do {
                    try FileManager().createSymbolicLink(atPath:arguments[3], withDestinationPath: arguments[2])
                    completionHandler("0")
                }
                catch {
                    let error = (error as NSError)
                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                        completionHandler("\(-underlyingError.code)")
                    } else {
                        completionHandler("\(-error.code)")
                    }
                }
                return
            } else if (arguments[1] == "readlink") {
                do {
                    let destination = try FileManager().destinationOfSymbolicLink(atPath:arguments[2])
                    completionHandler(destination)
                }
                catch {
                    // to remove ambiguity, add '\n' at the beginning
                    // this might fail if a link points to
                    let error = (error as NSError)
                    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                        completionHandler("\n\(-underlyingError.code)")
                    } else {
                        completionHandler("\n\(-error.code)")
                    }
                }
                return
            } else if (arguments[1] == "unlink") {
                let returnVal = unlink(arguments[2])
                if (returnVal != 0) {
                    completionHandler("\(-errno)")
                    errno = 0
                } else {
                    completionHandler("\(returnVal)")
                }
                return
            } else if (arguments[1] == "fsync") {
                if let fd = fileDescriptor(input: arguments[2]) {
                    let returnVal = fsync(fd)
                    if (returnVal != 0) {
                        completionHandler("\(-errno)")
                        errno = 0
                    } else {
                        completionHandler("\(returnVal)")
                    }
                    return
                }
                completionHandler("\(-EBADF)") // invalid file descriptor
                return
            } else if (arguments[1] == "ftruncate") {
                if let fd = fileDescriptor(input: arguments[2]) {
                    if let length = Int64(arguments[3]) {
                        let returnVal = ftruncate(fd, length)
                        if (returnVal != 0) {
                            completionHandler("\(-errno)")
                            errno = 0
                        } else {
                            completionHandler("\(returnVal)")
                        }
                        return
                    }
                    completionHandler("\(-EINVAL)") // invalid length
                    return
                }
                completionHandler("\(-EBADF)") // invalid file descriptor
                return
                //
                // Additions to WASI for easier interaction with the iOS underlying part: getenv, setenv, unsetenv
                // getcwd, chdir, fchdir, system.
                //
            } else if (arguments[1] == "getcwd") {
                let result = FileManager().currentDirectoryPath
                completionHandler(result)
                return
            } else if (arguments[1] == "chdir") {
                let result = changeDirectory(path: arguments[2]) // call cd_main and updates the ios current session
                completionHandler("\(result)") // true or false
                return
            } else if (arguments[1] == "fchdir") {
                if let fd = Int32(arguments[2]) {
                    let result = fchdir(fd)
                    if (result != 0) {
                        completionHandler("\(-errno)")
                        errno = 0
                    } else {
                        completionHandler("\(result)")
                    }
                } else {
                    completionHandler("-\(EBADF)") // bad file descriptor
                }
                return
            } else if (arguments[1] == "system") {
                // NSLog("launching command: \(arguments[2])")
                // NSLog("Launch: \(self.thread_stdin_copy)  \(self.thread_stdout_copy) \(self.thread_stderr_copy)")
                thread_stdin = thread_stdin_copy
                thread_stdout = thread_stdout_copy
                thread_stderr = thread_stderr_copy
                if let editor_env = ios_getenv("EDITOR") {
                    let editor = String(cString: editor_env)
                    if (arguments[2].hasPrefix(editor + " ")) {
                        // a Wasm command (nnn) is trying to start the editor on a file.
                        // We need to be smart
                        // TODO: do this for all interactive commands.
                        completionHandler("0") // this returns to WebAssembly, then we leave the command:
                        let commandBeforeEdit = self.currentCommand
                        // executeCommandAndWait does not work, executeCommand works (but it prints one extra prompt)
                        // DispatchQueue works, it also works if we use a Timer, or both.
                        DispatchQueue.main.async {
                            self.executeCommand(command: arguments[2])
                            self.executeCommand(command: commandBeforeEdit)
                        }
                        webView.evaluateJavaScript("inputString += 'q';") { (result, error) in
                            if let error = error { print(error) }
                        }
                        stdinString += "q" // It takes around 0.2 seconds for the command to end
                        return
                    }
                }
                let pid = ios_fork()
                var result = ios_system(arguments[2].decomposedStringWithCanonicalMapping)
                ios_waitpid(pid)
                ios_releaseThreadId(pid)
                if (result == 0) {
                    // If there's already been an error (e.g. "command not found") no need to ask for more.
                    result = ios_getCommandStatus()
                }
                completionHandler("\(result)")
                return
            } else if (arguments[1] == "getenv") {
                if let result = ios_getenv(arguments[2]) {
                    completionHandler(String(cString: result))
                } else {
                    completionHandler("0")
                }
                return
            } else if (arguments[1] == "setenv") {
                let force = Int32(arguments[4])
                let result = setenv(arguments[2], arguments[3], force!)
                if (result != 0) {
                    completionHandler("\(-errno)")
                    errno = 0
                } else {
                    completionHandler("\(result)")
                }
                return
            } else if (arguments[1] == "unsetenv") {
                let result = unsetenv(arguments[2])
                if (result != 0) {
                    completionHandler("\(-errno)")
                    errno = 0
                } else {
                    completionHandler("\(result)")
                }
                return
            } else if (arguments[1] == "utimensat") {
                var fd: Int32 = Int32(arguments[2]) ?? AT_FDCWD
                // Several definitions of AT_FDCWD, but they're all negative
                if (fd < 0) {
                    fd = AT_FDCWD
                }
                var flag: Int32 = Int32(arguments[3]) ?? 0 // path flags
                if ((flag & 0x1) != 0) {
                    // Not the same definition of AT_SYMLINK_NOFOLLOW between wasi-libc and iOS
                    flag |= AT_SYMLINK_NOFOLLOW
                }
                let path = arguments[4]
                if let atime_sec = Int(arguments[5]) {
                    let atime_nsec = Int(arguments[6]) ?? 0
                    let atime: timespec = timespec(tv_sec: atime_sec, tv_nsec: atime_nsec)
                    if let mtime_sec = Int(arguments[7]) {
                        let mtime_nsec = Int(arguments[8]) ?? 0
                        let mtime: timespec = timespec(tv_sec: mtime_sec, tv_nsec: mtime_nsec)
                        // var time = UnsafeMutablePointer<timeval>.allocate(capacity: 2)
                        var time = UnsafeMutablePointer<Darwin.timespec>.allocate(capacity: 2)
                        time[0] = atime
                        time[1] = mtime
                        // NSLog("utimensat, atime: \(atime) mtime: \(mtime)")
                        let returnVal = utimensat(fd, path, time, flag)
                        if (returnVal != 0) {
                            // NSLog("Error: " + String(cString: strerror(errno)))
                            completionHandler("\(-errno)")
                            errno = 0
                        } else {
                            completionHandler("\(returnVal)")
                        }
                        return
                    } else {
                        completionHandler("\(-EFAULT)") // time points out of process allocated space
                        return
                    }
                } else {
                    completionHandler("\(-EFAULT)") // time points out of process allocated space
                    return
                }
            } else if (arguments[1] == "futimes") {
                if let fd = fileDescriptor(input: arguments[2]) {
                    if let atime_sec = Int(arguments[3]) {
                        var atime_usec = Int32(arguments[4])
                        if (atime_usec == nil) {
                            atime_usec = 0
                        } else {
                            atime_usec = atime_usec! / 1000
                        }
                        let atime: timeval = timeval(tv_sec: atime_sec, tv_usec: atime_usec!)
                        if let mtime_sec = Int(arguments[5]) {
                            var mtime_usec = Int32(arguments[6])
                            if (mtime_usec == nil) {
                                mtime_usec = 0
                            } else {
                                mtime_usec = mtime_usec! / 1000
                            }
                            let mtime: timeval = timeval(tv_sec: mtime_sec, tv_usec: mtime_usec!)
                            var time = UnsafeMutablePointer<timeval>.allocate(capacity: 2)
                            time[0] = atime
                            time[1] = mtime
                            // NSLog("futimes, atime: \(atime) mtime: \(mtime)")
                            let returnVal = futimes(fd, time)
                            if (returnVal != 0) {
                                completionHandler("\(-errno)")
                                errno = 0
                            } else {
                                completionHandler("\(returnVal)")
                            }
                            return
                        } else {
                            completionHandler("\(-EFAULT)") // time points out of process allocated space
                            return
                        }
                    } else {
                        completionHandler("\(-EFAULT)") // time points out of process allocated space
                        return
                    }
                }
                completionHandler("\(-EBADF)") // invalid file descriptor
                return
            } else if (arguments[1] == "commandTerminated") {
                let returnCode = arguments[2]
                self.endWebAssemblyCommand(error: Int32(returnCode) ?? 0, message: arguments[3])
                completionHandler("done")
                return
            }
            // Not one of our commands:
            completionHandler("-1")
            return
        // End communication with webAssembly using libc
        // Start of JavaScriptCore extensions for interaction with filesystem
        } else if (title == "jsc") {
            // JSC extensions: readFile, writeFile...
            // Copied from the extensions in iOS_system, making them available to WkWebView JS interpreter.
            // Make sure we are on the right iOS session. This resets the current working directory.
            // TODO: that's one call to ios_switchSession. Reset?
            ios_switchSession(self.shellContext?.bytes)
            ios_setContext(self.shellContext?.bytes);
            if (arguments[1] == "readFile") {
                do {
                    completionHandler(try String(contentsOf: URL(fileURLWithPath: arguments[2]), encoding: .utf8))
                }
                catch {
                    // failed UTF8 encoding:
                    do {
                        completionHandler(try String(contentsOf: URL(fileURLWithPath: arguments[2]), encoding: .ascii))
                    }
                    catch {
                        completionHandler(error.localizedDescription)
                    }
                }
                return
            } else if (arguments[1] == "readFileBase64") {
                do {
                    completionHandler(try NSData(contentsOf: URL(fileURLWithPath: arguments[2])).base64EncodedString())
                }
                catch {
                    completionHandler(error.localizedDescription)
                }
                return
            } else if (arguments[1] == "writeFile") {
                do {
                    var content = prompt
                    content.removeFirst(arguments[0].count + 1 + arguments[1].count + 1 + arguments[2].count + 1)
                    try content.write(toFile: arguments[2], atomically: true, encoding: String.Encoding.utf8)
                    completionHandler("0")
                }
                catch {
                    completionHandler("-1\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "writeFileBase64") {
                do {
                    if let data = Data(base64Encoded: arguments[3], options: .ignoreUnknownCharacters) {
                        try data.write(to: URL(fileURLWithPath: arguments[2]))
                        completionHandler("0")
                    }
                }
                catch {
                    completionHandler("-1\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "listFiles") {
                do {
                    let items = try FileManager().contentsOfDirectory(atPath: arguments[2])
                    var returnString = ""
                    for item in items {
                        returnString = returnString + item + "\n"
                    }
                    completionHandler(returnString)
                }
                catch {
                    completionHandler("\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "isFile") {
                var isDirectory: ObjCBool = false
                let isFile = FileManager().fileExists(atPath: arguments[2], isDirectory: &isDirectory)
                if (isFile && !isDirectory.boolValue) {
                    completionHandler("1")
                } else {
                    completionHandler("0")
                }
                return
            } else if (arguments[1] == "isDirectory") {
                var isDirectory: ObjCBool = false
                let isFile = FileManager().fileExists(atPath: arguments[2], isDirectory: &isDirectory)
                if (isFile && isDirectory.boolValue) {
                    completionHandler("1")
                } else {
                    completionHandler("0")
                }
                return
            } else if (arguments[1] == "makeFolder") {
                do {
                    try FileManager().createDirectory(atPath: arguments[2], withIntermediateDirectories: true)
                    completionHandler("0")
                }
                catch {
                    completionHandler("-1\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "delete") {
                do {
                    try FileManager().removeItem(atPath: arguments[2])
                    completionHandler("0")
                }
                catch {
                    completionHandler("-1\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "move") {
                do {
                    try FileManager().moveItem(atPath: arguments[2], toPath: arguments[3])
                    completionHandler("0")
                }
                catch {
                    completionHandler("-1\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "copy") {
                do {
                    try FileManager().copyItem(atPath: arguments[2], toPath: arguments[3])
                    completionHandler("0")
                }
                catch {
                    completionHandler("-1\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "fileSize") {
                do {
                    //return [FileAttributeKey : Any]
                    let attr = try FileManager.default.attributesOfItem(atPath: arguments[2])
                    completionHandler("\(attr[FileAttributeKey.size] as? UInt64 ?? 0)")
                } catch {
                    completionHandler("-1\n" + error.localizedDescription)
                }
                return
            } else if (arguments[1] == "system") {
                // NSLog("Launch: \(self.thread_stdin_copy)  \(self.thread_stdin_copy) \(self.thread_stdin_copy)")
                thread_stdin = thread_stdin_copy
                thread_stdout = thread_stdout_copy
                thread_stderr = thread_stderr_copy
                let pid = ios_fork()
                var result = ios_system(arguments[2].decomposedStringWithCanonicalMapping)
                ios_waitpid(pid)
                ios_releaseThreadId(pid)
                if (result == 0) {
                    // If there's already been an error (e.g. "command not found") no need to ask for more.
                    result = ios_getCommandStatus()
                }
                completionHandler("\(result)")  
                return
            } else if (arguments[1] == "pickDirectory") {
                completionHandler("\(FileManager().currentDirectoryPath)")
                return
            }
        }
        // End of JavaScriptCore extensions
        // Code copied from Carnets for better interaction with Jupyter
        var message = ""
        var cancel = "Dismiss"
        var confirm = "OK"
        if (arguments.count > 1) {
            message = arguments[1]
        }
        let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
        
        alertController.addTextField { (textField) in
            textField.text = defaultText
        }

        if (arguments.count > 2) {
            cancel = arguments[2]
        }
        alertController.addAction(UIAlertAction(title: cancel, style: .default, handler: { (action) in
            completionHandler(nil)
        }))
        
        if (arguments.count > 3) {
            confirm = arguments[3]
        }
        alertController.addAction(UIAlertAction(title: confirm, style: .default, handler: { (action) in
            if let text = alertController.textFields?.first?.text {
                completionHandler(text)
            } else {
                completionHandler(defaultText)
            }
        }))
        
        if let presenter = alertController.popoverPresentationController {
            presenter.sourceView = self.view
        }
        
        let rootVC = self.window?.rootViewController
        // rootVC?.resignFirstResponder()
        rootVC?.present(alertController, animated: false, completion: { () -> Void in
            // TODO: insert here some magical line that will restore focus to the window
            // makeFirstResponder and makeKeyboardActive don't work
        })
        // webView.allowDisplayingKeyboardWithoutUserAction()
    }


    // Debugging navigation:
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // NSLog("navigationAction: \(navigationAction.request)")
        if navigationAction.targetFrame == nil {
            webView.stopLoading()
            webView.load(navigationAction.request)
        }
        return nil
    }
    
    func webView(_ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // NSLog("decidePolicyFor WKNavigationResponse: \(navigationResponse)")
        // NSLog("decidePolicyFor, url requested: \((navigationResponse.response as? HTTPURLResponse)?.url)")
        // NSLog("decidePolicyFor, webView.url?.path: \(webView.url?.path)")
        guard let statusCode
                = (navigationResponse.response as? HTTPURLResponse)?.statusCode else {
            // NSLog("decidePolicyFor: no http status code to act on")
            // if there's no http status code to act on, exit and allow navigation
            decisionHandler(.allow)
            return
        }
        if statusCode >= 400 {
            // NSLog("decidePolicyFor: status code: \(statusCode)")
            if let requestedUrl = (navigationResponse.response as? HTTPURLResponse)?.url {
                if (!requestedUrl.isFileURL
                    && (requestedUrl.host == "127.0.0.1" || requestedUrl.host == "localhost")
                    && requestedUrl.path == "/wasm.html") {
                    NSLog("failed to load wasm.html, restarting the server")
                    // if statusCode != 200..299 restart the server.
                    decisionHandler(.cancel)
                    startLocalWebServer()
                    // and reload the wasmWebView:
                    webView.reloadFromOrigin()
                    return
                }
            }
            decisionHandler(.cancel)
            return
        }
        // NSLog("decidePolicyFor: status code: \(statusCode)")
        decisionHandler(.allow)
    }

    
    // iOS 14: allow javascript evaluation
    func webView(_ webView: WKWebView,
          decidePolicyFor navigationAction: WKNavigationAction,
              preferences: WKWebpagePreferences,
              decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        // NSLog("decidePolicyFor WKNavigationAction, navigationType= \(navigationAction.navigationType)")
        navigationType = navigationAction.navigationType
        preferences.allowsContentJavaScript = true // The default value is true, but let's make sure.
        // NSLog("decidePolicyFor webView.url?.path: \(webView.url?.path)")
        decisionHandler(.allow, preferences)
    }
    
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        NSLog("finished loading, title= \(webView.title ?? "unknown"), host= \(webView.url?.host) path=\(webView.url?.path ?? "unknown"), navigation= \(navigation)")
        if (webView.url?.host == "localhost") && (webView.url?.path == "/wasm.html") {
            // host=="localhost" && path == "/wasm.html" --> make the terminal active
            NSLog("Back to the terminal. showWebView: \(showWebView)")
        }
        if (webView.title != nil) && (webView.title != "") {
            title = webView.title
        } else {
            title = webView.url?.lastPathComponent
        }
    }
}
