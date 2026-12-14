import AppKit
import InkyAudio
import InkyCore
import InkyHotkeys
import InkyInsertion
import InkyLLM
import InkyMLX
import InkyStorage
import InkyTranscription
import Observation
import os

/// Le chef d'orchestre d'une dictée.
///
/// Il relie les modules entre eux sans qu'ils se connaissent : les raccourcis
/// déclenchent l'enregistrement, l'audio part au moteur, le texte passe par la
/// mise en forme puis va à l'inserteur et à l'historique. Chaque module n'est vu
/// qu'à travers son API (ou son protocole pour le moteur et l'inserteur), ce qui
/// permet de les remplacer.
///
/// Machine à états :
///
///     idle ─raccourci─▶ preparing ─micro prêt─▶ recording ─relâché─▶ transcribing ─┬─────────────▶ idle
///                         │                       │                  (mise en forme) └▶ rewriting ─┘
///                         └──── ⎋ / autre touche ─┴─▶ idle (annulé)                   (modèle de prompt + IA)
@MainActor
@Observable
final class DictationController {
    enum Mode: Equatable { case pushToTalk, handsFree }

    enum Phase: Equatable {
        case idle
        /// Le micro démarre (50 à 200 ms, parfois plus en Bluetooth).
        case preparing(Mode)
        case recording(Mode)
        case transcribing
        /// Un modèle de prompt a été reconnu : l'IA rédige le texte final.
        case rewriting

        var mode: Mode? {
            switch self {
            case .preparing(let mode), .recording(let mode): mode
            default: nil
            }
        }
    }

    enum ModelStatus: Equatable {
        case notInstalled
        case loading(String)
        case ready(String)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var modelStatus: ModelStatus = .notInstalled
    /// Dernier texte dicté (accessible depuis le menu, au cas où l'insertion a échoué).
    private(set) var lastTranscript: String?
    private(set) var hotkeysActive = false
    /// Délai de démarrage du micro lors de la dernière dictée (diagnostic « 1re syllabe »).
    private(set) var lastMicStartupDelay: TimeInterval?

    // Dépendances
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored let permissions: PermissionsManager
    @ObservationIgnored let models: ModelManager
    @ObservationIgnored let vocabulary: VocabularyStore
    @ObservationIgnored let templates: TemplateStore
    /// Apple Intelligence (par défaut) et les modèles locaux téléchargés.
    @ObservationIgnored let appleLanguageModel: any LanguageModelProvider
    @ObservationIgnored let localModels: LocalModelStore
    /// Le modèle d'IA choisi dans les réglages (prompts IA, restructuration).
    var languageModel: any LanguageModelProvider {
        let id = settings.languageModelID
        if id != AppSettings.appleIntelligenceID, localModels.isInstalled(id), let local = localModels.provider(for: id) {
            return local
        }
        return appleLanguageModel
    }
    @ObservationIgnored let history: HistoryStore?
    @ObservationIgnored let overlay = OverlayController()
    @ObservationIgnored let hotkeys = EventTapMonitor()
    /// Deux moteurs possibles ; un seul est chargé en mémoire à la fois.
    @ObservationIgnored private let whisperEngine: any TranscriptionEngine
    @ObservationIgnored private let parakeetEngine: any TranscriptionEngine
    /// Moteur du modèle choisi.
    private var engine: any TranscriptionEngine {
        ModelCatalog.info(for: settings.selectedModelID)?.engine == .parakeet ? parakeetEngine : whisperEngine
    }
    @ObservationIgnored private let inserter: any TextInserter
    @ObservationIgnored private let recorder = AudioRecorder()
    @ObservationIgnored private let media = MediaPlayback()

    // État d'une dictée en cours
    @ObservationIgnored private var recordingStartedAt: Date?
    @ObservationIgnored private var targetApp: NSRunningApplication?
    @ObservationIgnored private var maxDurationTask: Task<Void, Never>?
    @ObservationIgnored private var loadedModelID: String?
    @ObservationIgnored private let logger = Logger(subsystem: "com.byteonedev.inky", category: "dictation")

    /// Sécurité : un enregistrement mains libres oublié s'arrête tout seul.
    private let maxRecordingDuration: Duration = .seconds(600)
    /// En dessous, c'est un appui accidentel : on ignore.
    private let minRecordingDuration: TimeInterval = 0.3
    /// Pic sonore minimal : en dessous, on considère qu'il n'y a pas eu de voix.
    private let silencePeakThreshold: Float = 0.015

    init(
        settings: AppSettings,
        permissions: PermissionsManager,
        models: ModelManager,
        vocabulary: VocabularyStore,
        templates: TemplateStore,
        history: HistoryStore?,
        languageModel: any LanguageModelProvider = AppleLanguageModel(),
        localModels: LocalModelStore,
        whisperEngine: any TranscriptionEngine = WhisperKitEngine(),
        parakeetEngine: any TranscriptionEngine = ParakeetEngine(),
        inserter: any TextInserter = PasteboardInserter()
    ) {
        self.settings = settings
        self.permissions = permissions
        self.models = models
        self.vocabulary = vocabulary
        self.templates = templates
        self.appleLanguageModel = languageModel
        self.localModels = localModels
        self.history = history
        self.whisperEngine = whisperEngine
        self.parakeetEngine = parakeetEngine
        self.inserter = inserter

        // Le callback de l'event tap doit rendre la main en quelques
        // microsecondes : on traite l'action juste après, dans une tâche à part
        // (démarrer le micro prend 50 à 200 ms).
        hotkeys.onAction = { [weak self] action in
            Task { @MainActor in self?.handle(action) }
        }
        recorder.onLevel = { [weak self] level in
            // Thread audio → thread principal.
            Task { @MainActor in self?.overlay.model.push(level: level) }
        }
        recorder.onReady = { [weak self] delay in
            Task { @MainActor in self?.microphoneReady(after: delay) }
        }
        overlay.model.onClick = { [weak self] in self?.overlayClicked() }
        overlay.model.onCancel = { [weak self] in self?.cancelRecording() }
    }

    // MARK: - Démarrage

    /// À appeler une fois au lancement de l'app.
    func start() {
        applyShortcuts()
        applyOverlaySettings()
        startHotkeysIfPossible()
        Task { await loadSelectedModel() }
        purgeHistory()
        #if DEBUG
        // `--args -overlayDemo YES` : fait défiler les états de la pastille
        // (pour vérifier son apparence sans dicter).
        if UserDefaults.standard.bool(forKey: "overlayDemo") { runOverlayDemo() }
        #endif

        // Réagir aux changements de réglages et d'état, sans que les vues aient
        // à prévenir le contrôleur.
        observe { [settings] in (settings.pushToTalkShortcut, settings.handsFreeShortcut) } then: { [weak self] in
            self?.applyShortcuts()
        }
        observe { [settings] in settings.selectedModelID } then: { [weak self] in
            Task { await self?.loadSelectedModel() }
        }
        observe { [models] in models.installed } then: { [weak self] in
            // Un téléchargement vient de finir (ou un modèle a été supprimé).
            Task { await self?.loadSelectedModel() }
        }
        observe { [permissions] in permissions.accessibility } then: { [weak self] in
            self?.startHotkeysIfPossible()
        }
        observe { [settings] in settings.isEnabled } then: { [weak self] in
            self?.enabledChanged()
        }
        observe { [settings] in
            (settings.overlayPosition, settings.overlayEnabled, settings.overlayAlwaysVisible, settings.overlayShowsTimer, settings.overlayStyle, settings.overlayFinish)
        } then: { [weak self] in
            self?.applyOverlaySettings()
        }
        // Modèle d'IA local choisi : on le charge tout de suite en arrière-plan
        // (2 à 5 s), pour que la première restructuration soit rapide.
        prepareLanguageModel()
        observe { [settings, localModels] in (settings.languageModelID, localModels.installed) } then: { [weak self] in
            self?.prepareLanguageModel()
        }
        observe { [settings] in settings.historyRetention } then: { [weak self] in
            self?.purgeHistory()
        }
        // Purge périodique (toutes les heures) pour une app qui reste ouverte des jours.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                self?.purgeHistory()
            }
        }
    }

    /// Le tap clavier exige l'Accessibilité : on (re)tente dès qu'elle est accordée.
    func startHotkeysIfPossible() {
        if permissions.accessibility && settings.isEnabled {
            hotkeysActive = hotkeys.start()
        } else {
            hotkeys.stop()
            hotkeysActive = false
        }
    }

    private func enabledChanged() {
        if !settings.isEnabled { cancelRecording(silently: true) }
        startHotkeysIfPossible()
        applyOverlaySettings()
    }

    private func applyShortcuts() {
        hotkeys.stateMachine.pushToTalk = settings.pushToTalkShortcut
        hotkeys.stateMachine.handsFree = settings.handsFreeShortcut
        hotkeys.stateMachine.reset()
        overlay.model.hint = "Clique ou maintiens \(settings.pushToTalkShortcut.displayString) pour dicter"
        overlay.model.shortcutLabel = settings.pushToTalkShortcut.displayString
    }

    private func applyOverlaySettings() {
        overlay.position = settings.overlayPosition
        overlay.showsWhileDictating = settings.overlayEnabled
        overlay.alwaysVisible = settings.overlayAlwaysVisible
        overlay.isEnabled = settings.isEnabled
        overlay.model.showsTimer = settings.overlayShowsTimer
        overlay.model.style = settings.overlayStyle
        overlay.model.finish = settings.overlayFinish
        overlay.refresh()
    }

    // MARK: - Modèle

    func loadSelectedModel() async {
        let id = settings.selectedModelID
        guard models.isInstalled(id) else {
            loadedModelID = nil
            await whisperEngine.unload()
            await parakeetEngine.unload()
            modelStatus = .notInstalled
            return
        }
        // Déjà chargé (ou en cours) : rien à faire.
        if loadedModelID == id { return }
        loadedModelID = id
        let name = ModelCatalog.info(for: id)?.displayName ?? id
        modelStatus = .loading(name)
        // Libérer l'autre moteur : Whisper occupe ~1 Go de mémoire.
        let engine = self.engine
        let other = ModelCatalog.info(for: id)?.engine == .parakeet ? whisperEngine : parakeetEngine
        await other.unload()
        do {
            try await engine.load(modelAt: models.folder(for: id))
            // L'utilisateur a pu changer de modèle pendant le chargement.
            if settings.selectedModelID == id { modelStatus = .ready(name) }
        } catch {
            logger.error("Chargement du modèle impossible : \(error.localizedDescription, privacy: .public)")
            modelStatus = .failed(error.localizedDescription)
            loadedModelID = nil
        }
    }

    // MARK: - Raccourcis et clic sur la pastille

    private func handle(_ action: HotkeyAction) {
        guard settings.isEnabled else { return }
        switch (action, phase.mode) {
        case (.pushToTalkBegan, nil) where phase == .idle:
            startRecording(.pushToTalk)
        case (.pushToTalkEnded, .pushToTalk?):
            finishRecording()
        case (.pushToTalkCancelled, .pushToTalk?):
            cancelRecording()
        case (.handsFreeToggled, nil) where phase == .idle:
            startRecording(.handsFree)
        case (.handsFreeToggled, _?):
            finishRecording()
        case (.cancel, _?):
            cancelRecording()
        default:
            break // ex. raccourci pressé pendant une transcription : ignoré
        }
    }

    private func overlayClicked() {
        switch phase {
        case .idle: startRecording(.handsFree)
        case .preparing, .recording: finishRecording()
        case .transcribing, .rewriting: break
        }
    }

    // MARK: - Enregistrement

    func startRecording(_ mode: Mode) {
        guard phase == .idle, settings.isEnabled else { return }

        // Pré-requis, avec un message clair pour chaque cas.
        permissions.refresh()
        guard permissions.microphone == .granted else {
            overlay.flash("Accès au micro refusé. Ouvre les réglages d'Inky.", isError: true)
            if permissions.microphone == .notDetermined { Task { await permissions.requestMicrophone() } }
            return
        }
        switch modelStatus {
        case .ready: break
        case .loading: overlay.flash("Modèle en cours de chargement, patiente quelques secondes…"); return
        case .notInstalled: overlay.flash("Aucun modèle installé : Réglages › Modèles.", isError: true); return
        case .failed: overlay.flash("Le modèle n'a pas pu être chargé.", isError: true); return
        }

        // On retient l'app cible maintenant : c'est là que l'utilisateur dicte.
        targetApp = NSWorkspace.shared.frontmostApplication

        // La pastille passe en « Attends… » AVANT de démarrer le micro.
        phase = .preparing(mode)
        overlay.show(.preparing)
        // La musique ou la vidéo en cours se met en pause (relancée à la fin).
        if settings.pauseMediaWhileDictating { media.pauseForDictation() }
        do {
            try recorder.start(deviceUID: settings.inputDeviceUID)
        } catch {
            media.resumeAfterDictation()
            phase = .idle
            overlay.flash(error.localizedDescription, isError: true)
            return
        }
        recordingStartedAt = Date()
        hotkeys.stateMachine.escapeCancels = true

        maxDurationTask = Task { [weak self, maxRecordingDuration] in
            try? await Task.sleep(for: maxRecordingDuration)
            guard !Task.isCancelled else { return }
            self?.finishRecording()
        }
    }

    /// Premier tampon audio reçu : on peut parler.
    private func microphoneReady(after delay: TimeInterval) {
        guard case .preparing(let mode) = phase else { return }
        lastMicStartupDelay = delay
        logger.info("Micro prêt en \(Int(delay * 1000), privacy: .public) ms")
        phase = .recording(mode)
        overlay.show(.recording(handsFree: mode == .handsFree, startedAt: Date()))
        playSound("Tink")
    }

    func cancelRecording(silently: Bool = false) {
        guard phase.mode != nil else { return }
        recorder.cancel()
        endRecordingState()
        phase = .idle
        if silently { overlay.hide() } else { overlay.flash("Annulé", duration: .seconds(0.8)) }
    }

    func finishRecording() {
        if case .preparing = phase {
            // Relâché avant même que le micro soit prêt : appui accidentel.
            cancelRecording(silently: true)
            return
        }
        guard case .recording = phase else { return }
        let clip = recorder.stop()
        let stoppedAt = Date()
        endRecordingState()
        playSound("Pop")

        guard clip.duration >= minRecordingDuration else {
            phase = .idle
            overlay.hide()
            return
        }
        guard clip.peak >= silencePeakThreshold else {
            phase = .idle
            overlay.flash("Aucune voix détectée (vérifie le micro choisi).", isError: true)
            return
        }

        phase = .transcribing
        overlay.show(.transcribing)
        Task { await transcribeAndInsert(clip, stoppedAt: stoppedAt) }
    }

    private func endRecordingState() {
        media.resumeAfterDictation()
        maxDurationTask?.cancel()
        maxDurationTask = nil
        hotkeys.stateMachine.escapeCancels = false
    }

    // MARK: - Transcription → mise en forme → insertion → historique

    private func transcribeAndInsert(_ clip: AudioClip, stoppedAt: Date) async {
        defer { phase = .idle }
        let options = TranscriptionOptions(language: settings.language, prompt: vocabulary.prompt, vocabulary: vocabulary.words)

        let output: TranscriptionOutput
        do {
            output = try await engine.transcribe(clip, options: options)
        } catch {
            logger.error("Transcription échouée : \(error.localizedDescription, privacy: .public)")
            overlay.flash("Échec de la transcription.", isError: true)
            return
        }

        let context = ProcessingContext(
            appBundleID: targetApp?.bundleIdentifier,
            appName: targetApp?.localizedName,
            language: output.language
        )
        let spoken = TextPipeline(options: settings.formatting, rules: vocabulary.rules).format(output.text, context: context)
        guard !spoken.isEmpty else {
            overlay.flash("Rien de compréhensible n'a été entendu.")
            return
        }

        // Modèle de prompt : la dictée commence-t-elle par une phrase déclencheuse ?
        var text = spoken
        var notice: String?
        if settings.templatesEnabled, let match = TemplateMatcher.match(spoken, in: templates.templates) {
            guard let result = await applyTemplate(match) else { return }
            text = result.text
            notice = result.notice
        } else {
            switch restructuringPlan(for: spoken) {
            case .ai: text = await restructure(spoken)
            case .paragraphs: text = Restructuring.paragraphs(spoken)
            case .none: break
            }
        }
        if settings.smartSpacing, AXIsProcessTrusted() {
            text = FocusedTextContext.applySmartSpacing(to: text, previous: FocusedTextContext.characterBeforeCursor())
        }
        // Garde-fou sécurité : dans un terminal, coller un retour à la ligne
        // EXÉCUTE la commande. Quelle que soit l'origine du saut de ligne
        // (commande vocale « à la ligne », liste, réponse de l'IA), on le
        // remplace par une espace : l'utilisateur garde la main sur ↩.
        if let bundleID = targetApp?.bundleIdentifier, Self.terminals.contains(bundleID) {
            text = Self.singleLine(text)
        }
        lastTranscript = text

        // Insertion
        if let pasteboardInserter = inserter as? PasteboardInserter {
            pasteboardInserter.restoreClipboard = settings.restoreClipboard
            pasteboardInserter.restoreDelay = .milliseconds(settings.restoreDelayMs)
        }
        do {
            try await inserter.insert(text)
            if let notice {
                overlay.flash(notice, isError: true, duration: .seconds(4))
            } else {
                overlay.hide()
            }
        } catch .secureInputActive {
            overlay.flash("Champ sécurisé : texte copié, colle-le avec ⌘V.", isError: true, duration: .seconds(4))
        } catch .accessibilityNotGranted {
            overlay.flash("Accessibilité non autorisée : texte copié, colle-le avec ⌘V.", isError: true, duration: .seconds(4))
        } catch {
            overlay.flash("Insertion impossible : texte copié dans le presse-papier.", isError: true)
        }

        let latency = Date().timeIntervalSince(stoppedAt)
        logger.info("Dictée : \(clip.duration, format: .fixed(precision: 1), privacy: .public) s audio, transcription \(output.processingTime, format: .fixed(precision: 2), privacy: .public) s, fin de parole → insertion \(latency, format: .fixed(precision: 2), privacy: .public) s")

        saveToHistory(text: text, spoken: spoken, raw: output.text, clip: clip, output: output)
    }

    private func prepareLanguageModel() {
        let id = settings.languageModelID
        localModels.unloadAll(except: id)
        guard id != AppSettings.appleIntelligenceID, localModels.isInstalled(id), let local = localModels.provider(for: id) else { return }
        Task.detached(priority: .utility) { await local.preload() }
    }

    // MARK: - Restructuration (listes, sous-niveaux, paragraphes)

    /// Apps où un texte sur plusieurs lignes serait dangereux : dans un
    /// terminal, un retour à la ligne exécute la commande.
    static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "io.alacritty", "org.alacritty",
        "com.github.wez.wezterm", "co.zeit.hyper", "org.tabby",
    ]

    /// Remplace tous les sauts de ligne (y compris \r et les séparateurs Unicode)
    /// par des espaces, et retire ceux de fin.
    static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func restructuringPlan(for text: String) -> Restructuring.Plan {
        guard settings.smartStructure else { return .none }
        if let bundleID = targetApp?.bundleIdentifier, Self.terminals.contains(bundleID) { return .none }
        let plan = Restructuring.plan(for: text)
        // Sans IA disponible : seulement les paragraphes par règles.
        if plan == .ai, !languageModel.availability().isAvailable { return .none }
        return plan
    }

    /// Restructure la dictée avec l'IA. Au moindre doute (trop lent, infidèle,
    /// erreur), on garde la dictée telle quelle : on ne perd jamais de texte.
    private func restructure(_ text: String) async -> String {
        phase = .rewriting
        overlay.show(.rewriting("Mise en forme"))
        let started = Date()
        let model = languageModel
        let request = Restructuring.request(for: text)
        // Délai maximal : au-delà, mieux vaut insérer la dictée brute tout de suite.
        // Les modèles locaux (MLX) sont 2 à 4 fois plus lents qu'Apple Intelligence.
        let isLocal = model is LocalLanguageModel
        let timeout = isLocal ? max(10.0, Double(WordCounter.count(text)) / 15) : max(4.0, Double(WordCounter.count(text)) / 40)
        let response: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask { try? await model.generate(request) }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let elapsed = Date().timeIntervalSince(started)
        guard let response, let accepted = Restructuring.accept(response, original: text) else {
            logger.info("Restructuration ignorée (\(elapsed, format: .fixed(precision: 2), privacy: .public) s)")
            return text
        }
        logger.info("Restructuration en \(elapsed, format: .fixed(precision: 2), privacy: .public) s")
        return accepted
    }

    // MARK: - Modèles de prompts

    /// Applique un modèle de prompt reconnu. Renvoie le texte à insérer (et un
    /// éventuel avertissement à afficher), ou `nil` s'il n'y a rien à insérer.
    ///
    /// En cas de problème avec l'IA, on n'insère pas rien : on retombe sur le
    /// texte dicté, tel quel, pour ne jamais perdre ce que l'utilisateur a dit.
    private func applyTemplate(_ match: TemplateMatch) async -> (text: String, notice: String?)? {
        let template = match.template
        guard template.usesAI else {
            return (TemplateRenderer.fill(template, content: match.content), nil)
        }
        if match.content.isEmpty && !template.includesFieldText {
            overlay.flash("Dis ta demande juste après « \(template.trigger) ».")
            return nil
        }
        if case .unavailable(let reason) = languageModel.availability() {
            return match.content.isEmpty ? nil : (match.content, "IA indisponible : \(reason)")
        }

        phase = .rewriting
        overlay.show(.rewriting(template.name))
        // Le texte déjà écrit dans le champ (pour « compléter un mail »).
        let fieldText = template.includesFieldText && AXIsProcessTrusted()
            ? FocusedTextContext.textBeforeCursor(maxLength: 6000)
            : nil
        let request = TemplateRenderer.request(for: template, content: match.content, fieldText: fieldText)
        let started = Date()
        do {
            let response = TemplateRenderer.removeEcho(of: fieldText, from: TemplateRenderer.cleanResponse(try await languageModel.generate(request)))
            logger.info("Modèle de prompt appliqué en \(Date().timeIntervalSince(started), format: .fixed(precision: 2), privacy: .public) s")
            if response.isEmpty { return match.content.isEmpty ? nil : (match.content, "L'IA n'a rien renvoyé : texte dicté inséré tel quel.") }
            return (response, nil)
        } catch {
            logger.error("Modèle de prompt : \(error.localizedDescription, privacy: .public)")
            let message = "IA : \(error.localizedDescription) Texte dicté inséré tel quel."
            return match.content.isEmpty ? nil : (match.content, message)
        }
    }

    // MARK: - Historique et statistiques

    /// - Parameters:
    ///   - text: texte inséré (éventuellement rédigé par l'IA) ;
    ///   - spoken: texte dicté, mis en forme : c'est lui qui compte pour les statistiques.
    private func saveToHistory(text: String, spoken: String, raw: String, clip: AudioClip, output: TranscriptionOutput) {
        guard let history else { return }
        let usage = settings.collectStats
            ? UsageRecord(
                wordCount: WordCounter.count(spoken),
                audioDuration: clip.duration,
                appName: targetApp?.localizedName,
                appBundleID: targetApp?.bundleIdentifier
            )
            : nil
        guard settings.historyRetention != .never else {
            // Historique désactivé : seulement les nombres, si les stats sont actives.
            if let usage {
                Task.detached(priority: .utility) { try? history.addUsage(usage) }
            }
            return
        }
        let keepAudio = settings.keepAudio
        let entry = HistoryEntry(
            text: text,
            rawText: raw,
            audioDuration: clip.duration,
            processingTime: output.processingTime,
            modelID: settings.selectedModelID,
            language: output.language,
            appName: targetApp?.localizedName,
            appBundleID: targetApp?.bundleIdentifier,
            audioFileName: keepAudio ? history.newAudioFileName() : nil
        )
        // Encodage audio + écriture SQLite hors du thread principal.
        Task.detached(priority: .utility) { [logger] in
            do {
                if let name = entry.audioFileName {
                    try AudioFileWriter.writeM4A(clip, to: history.audioDirectory.appending(path: name))
                }
                try history.add(entry, usage: usage)
            } catch {
                logger.error("Historique : \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func purgeHistory() {
        guard let history else { return }
        let retention = settings.historyRetention
        Task.detached(priority: .background) {
            try? history.purge(retention: retention)
        }
    }

    // MARK: - Utilitaires

    #if DEBUG
    private func runOverlayDemo() {
        if let raw = UserDefaults.standard.string(forKey: "overlayDemoStyle"), let style = OverlayStyle(rawValue: raw) {
            overlay.model.style = style
        }
        if let raw = UserDefaults.standard.string(forKey: "overlayDemoFinish"), let finish = RadioFinish(rawValue: raw) {
            overlay.model.finish = finish
        }
        Task { @MainActor [overlay] in
            let steps: [OverlayModel.Phase] = [
                .idle,
                .preparing,
                .recording(handsFree: false, startedAt: Date()),
                .recording(handsFree: true, startedAt: Date()),
                .transcribing,
                .rewriting("Prompt pour une IA"),
                .message("IA indisponible : le modèle n'est pas encore prêt.", isError: true),
            ]
            for step in steps {
                overlay.show(step)
                for _ in 0..<30 {
                    overlay.model.push(level: Float.random(in: 0...0.5))
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            overlay.hide()
        }
    }
    #endif

    private func playSound(_ name: String) {
        guard settings.playSounds else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    /// Appelle `action` à chaque changement de la valeur lue dans `value`.
    ///
    /// `withObservationTracking` enregistre les propriétés `@Observable` lues
    /// dans `value`, et appelle `onChange` **une seule fois** à leur prochain
    /// changement : on se réabonne donc à chaque fois (d'où la récursion).
    private func observe<T>(_ value: @escaping @MainActor () -> T, then action: @escaping @MainActor () -> Void) {
        withObservationTracking {
            _ = value()
        } onChange: {
            Task { @MainActor [weak self] in
                action()
                self?.observe(value, then: action)
            }
        }
    }
}
