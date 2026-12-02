import AppKit
import CoreAudio
import Foundation
import os
import ServiceManagement

@MainActor
final class MixerModel: ObservableObject {
    struct AppEntry: Identifiable, Equatable {
        let id: String            // bundle ID do app "dono" (ou pid:N)
        let name: String
        let icon: NSImage?
        let processObjectIDs: [AudioObjectID]
        let isPlaying: Bool
        /// Com o microfone aberto (em chamada): o som costuma vir logo em seguida.
        let isCapturing: Bool

        static func == (a: AppEntry, b: AppEntry) -> Bool {
            a.id == b.id && a.name == b.name && a.processObjectIDs == b.processObjectIDs
                && a.isPlaying == b.isPlaying && a.isCapturing == b.isCapturing
        }
    }

    /// Saída escolhida para um app. O nome fica guardado para mostrar o dispositivo mesmo desconectado.
    struct Route: Equatable {
        let uid: String
        let name: String
    }

    @Published private(set) var apps: [AppEntry] = []
    @Published private(set) var gains: [String: Float] = [:]
    @Published private(set) var muted: Set<String> = []
    /// Apps que tocam num dispositivo próprio em vez da saída padrão do Mac.
    @Published private(set) var routes: [String: Route] = [:]
    /// Saídas que um app pode usar (as mesmas do seletor de Saída).
    @Published private(set) var routableOutputs: [Route] = []
    @Published private(set) var outputName = ""
    @Published private(set) var outputDevices: [CA.Device] = []
    @Published private(set) var inputDevices: [CA.Device] = []
    @Published private(set) var currentOutputID = AudioDeviceID(kAudioObjectUnknown)
    @Published private(set) var currentInputID = AudioDeviceID(kAudioObjectUnknown)
    /// Fones Bluetooth pareados que não estão no Core Audio (ex.: AirPods ligados ao iPhone).
    @Published private(set) var bluetoothHeadsets: [BluetoothAudio.Headset] = []
    @Published private(set) var connectingAddress: String?
    @Published var lastError: String?
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    /// Chamada, mudo do microfone e gravação/transcrição.
    let meeting = MeetingController()
    /// Volume por aba (Chrome e outros navegadores Chromium), via extensão.
    let browserTabs = BrowserTabs()

    private var taps: [String: ProcessTap] = [:]
    private var pendingTeardown: [String: Task<Void, Never>] = [:]
    private var outputUID: String?
    private var timer: Timer?
    private let defaults = UserDefaults.standard
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    init() {
        if let stored = defaults.dictionary(forKey: "gains") as? [String: Double] {
            gains = stored.mapValues { Float($0) }
        }
        muted = Set(defaults.stringArray(forKey: "muted") ?? [])
        if let stored = defaults.dictionary(forKey: "routes") as? [String: [String: String]] {
            routes = stored.compactMapValues { r in
                guard let uid = r["uid"], let name = r["name"] else { return nil }
                return Route(uid: uid, name: name)
            }
        }

        meeting.requestDeviceRefresh = { [weak self] in
            self?.refreshDevices()
            self?.refresh()
        }
        updateOutputDevice()
        refreshDevices()
        refresh()
        installListeners()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    // MARK: API para a UI

    func gain(for id: String) -> Float { gains[id] ?? 1 }
    func isMuted(_ id: String) -> Bool { muted.contains(id) }

    func setGain(_ value: Float, for id: String) {
        var g = (value * 100).rounded() / 100
        if abs(g - 1) < 0.03 { g = 1 } // "imã" em 100%
        if g == 1 { gains.removeValue(forKey: id) } else { gains[id] = g }
        persist()
        sync(id)
    }

    func toggleMute(_ id: String) {
        if muted.contains(id) { muted.remove(id) } else { muted.insert(id) }
        persist()
        sync(id)
    }

    func route(for id: String) -> Route? { routes[id] }

    /// Manda o som do app para um dispositivo específico; `nil` volta para a saída padrão do Mac.
    func setRoute(_ route: Route?, for id: String) {
        routes[id] = route
        persist()
        sync(id)
    }

    func resetAll() {
        gains.removeAll()
        muted.removeAll()
        persist()
        for id in Array(taps.keys) { destroyTap(id) }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = String(localized: "Abrir ao iniciar sessão: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Descoberta de apps

    func refresh() {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        var groups: [String: (app: NSRunningApplication?, objects: [AudioObjectID], playing: Bool, capturing: Bool, fallbackName: String)] = [:]

        let processes = CA.audioProcesses()
        for proc in processes where proc.pid != ownPID {
            let owner = ownerApp(for: proc, running: running)
            let key = owner?.bundleIdentifier ?? proc.bundleID ?? "pid:\(proc.pid)"
            var g = groups[key] ?? (owner, [], false, false, proc.bundleID ?? "PID \(proc.pid)")
            g.objects.append(proc.objectID)
            g.playing = g.playing || proc.isRunningOutput
            g.capturing = g.capturing || proc.isRunningInput
            groups[key] = g
        }

        // Chamada em andamento = algum app de usuário com o microfone aberto.
        meeting.ownProcessObject = processes.first { $0.pid == ownPID }?.objectID
        meeting.updateCall(apps: groups.values.compactMap { $0.capturing ? $0.app?.localizedName : nil }.sorted())
        meeting.refreshMic(device: currentInputID)

        let entries = groups.compactMap { key, g -> AppEntry? in
            guard g.playing || isAdjusted(key) else { return nil }
            return AppEntry(id: key,
                            name: g.app?.localizedName ?? g.fallbackName,
                            icon: g.app?.icon,
                            processObjectIDs: g.objects.sorted(),
                            isPlaying: g.playing,
                            isCapturing: g.capturing)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        if entries != apps { apps = entries }

        // Vigia os processos dos apps ajustados: o tap entra assim que um deles liga o áudio.
        watchIO(of: Set(groups.filter { isAdjusted($0.key) }.flatMap { $0.value.objects }))

        // Aplica ganhos salvos a apps que apareceram e remove taps de apps que sumiram.
        let present = Set(entries.map(\.id))
        for id in taps.keys where !present.contains(id) { destroyTap(id) }
        for entry in entries { sync(entry.id) }
    }

    /// Helpers (ex.: "Google Chrome Helper", serviços XPC do Teams) são agrupados no app principal.
    private func ownerApp(for proc: CA.AudioProcess, running: [NSRunningApplication]) -> NSRunningApplication? {
        var pid: pid_t? = proc.pid
        for _ in 0..<6 {
            guard let p = pid else { break }
            if let app = running.first(where: { $0.processIdentifier == p }) { return app }
            pid = CA.parentPID(of: p)
        }
        if let bid = proc.bundleID {
            return running
                .filter { app in app.bundleIdentifier.map { bid.hasPrefix($0) } ?? false }
                .max { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }
        }
        return nil
    }

    // MARK: Taps

    private func effectiveGain(_ id: String) -> Float { muted.contains(id) ? 0 : (gains[id] ?? 1) }

    /// Quanto o tap fica de pé depois que o app para: pausas curtas não recriam nada.
    private static let idleLinger: Duration = .seconds(10)

    /// Volume ou saída diferentes do padrão.
    private func isAdjusted(_ id: String) -> Bool {
        gains[id] != nil || muted.contains(id) || routes[id] != nil
    }

    /// Onde o app deve tocar: a saída escolhida para ele, se estiver conectada; senão, a padrão do Mac.
    private func targetOutput(_ id: String) -> String? {
        if let route = routes[id], routableOutputs.contains(where: { $0.uid == route.uid }) { return route.uid }
        return outputUID
    }

    /// O tap só é necessário com o app ativo e com volume ou saída diferentes do padrão.
    /// "Ativo" inclui só o microfone aberto: numa chamada o som vem logo depois, e o tap já está pronto.
    private func needsTap(_ id: String) -> Bool {
        guard let entry = apps.first(where: { $0.id == id }), entry.isPlaying || entry.isCapturing else { return false }
        return effectiveGain(id) != 1 || targetOutput(id) != outputUID
    }

    private func sync(_ id: String) {
        guard let entry = apps.first(where: { $0.id == id }) else { return }
        let g = effectiveGain(id)
        let target = targetOutput(id)

        // Só existe tap com o app ativo. Um tap de pé num app parado mantinha a saída ligada à toa
        // e, do jeito que era criado, impedia o app de abrir o microfone (ver ProcessTap).
        if !needsTap(id) {
            guard let tap = taps[id] else { return }
            // Saída desfeita ou trocada: sai já, para o som não continuar no dispositivo antigo.
            if tap.outputUID != target { return destroyTap(id) }
            tap.gain = g
            // Desfaz com atraso para não recriar a cada passagem do slider por 100% nem a cada pausa.
            guard pendingTeardown[id] == nil else { return }
            let delay = entry.isPlaying || entry.isCapturing ? Duration.seconds(1.5) : Self.idleLinger
            pendingTeardown[id] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled else { return }
                self.pendingTeardown[id] = nil
                if !self.needsTap(id) { self.destroyTap(id) }
            }
            return
        }

        pendingTeardown.removeValue(forKey: id)?.cancel()

        if let tap = taps[id], tap.processObjectIDs == Set(entry.processObjectIDs), tap.outputUID == target {
            tap.gain = g
            return
        }

        taps.removeValue(forKey: id)?.invalidate()
        guard let target else { lastError = String(localized: "Nenhum dispositivo de saída encontrado."); return }
        do {
            taps[id] = try ProcessTap(processObjectIDs: entry.processObjectIDs, outputUID: target, name: entry.name, gain: g)
            lastError = nil
            Self.log.notice("tap criado: \(entry.name, privacy: .public)")
        } catch {
            lastError = String(localized: "\(error.localizedDescription). Verifique Ajustes > Privacidade e Segurança > Gravação de Tela e Áudio do Sistema.")
        }
    }

    private func destroyTap(_ id: String) {
        pendingTeardown.removeValue(forKey: id)?.cancel()
        guard let tap = taps.removeValue(forKey: id) else { return }
        tap.invalidate()
        Self.log.notice("tap removido: \(id, privacy: .public)")
    }

    private static let log = Logger(subsystem: "com.wellingtonmota.volmix", category: "tap")

    /// Processos vigiados e o bloco registrado em cada um (preciso para tirar o aviso depois).
    private var watchedIO: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]

    /// Avisa na hora em que um destes processos liga ou desliga o áudio, sem esperar o timer de 2 s:
    /// como o tap só existe com o app tocando, cada instante de atraso é som no volume original.
    /// O aviso é o de "tem áudio rodando" (`IsRunning`); os de saída e de entrada separados existem
    /// como propriedade mas não avisam (conferido no macOS 26).
    private func watchIO(of objects: Set<AudioObjectID>) {
        var addr = CA.address(kAudioProcessPropertyIsRunning)
        for (object, block) in watchedIO where !objects.contains(object) {
            AudioObjectRemovePropertyListenerBlock(object, &addr, .main, block)
            watchedIO[object] = nil
        }
        for object in objects where watchedIO[object] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            }
            if AudioObjectAddPropertyListenerBlock(object, &addr, .main, block) == noErr {
                watchedIO[object] = block
            }
        }
    }

    // MARK: Dispositivos

    func selectOutput(_ id: AudioDeviceID) {
        do {
            try CA.setDefault(kAudioHardwarePropertyDefaultOutputDevice, to: id)
            // Sons do sistema (alertas) acompanham a saída escolhida.
            try? CA.setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, to: id)
        } catch { lastError = error.localizedDescription }
    }

    func selectInput(_ id: AudioDeviceID) {
        do { try CA.setDefault(kAudioHardwarePropertyDefaultInputDevice, to: id) }
        catch { lastError = error.localizedDescription }
    }

    /// Dispositivos que não fazem sentido no seletor do próprio DeadNoise: o microfone virtual
    /// (é para os apps de chamada; escolher aqui faria o DeadNoise ler a própria saída), o canal
    /// interno do driver e os aggregates que o DeadNoise/Core Audio criam para os taps.
    private static func isInternal(_ device: AudioDeviceID) -> Bool {
        guard let uid = CA.deviceUID(device) else { return false }
        return uid == MicDenoiser.micUID
            || uid == MicDenoiser.appIOUID
            || uid.hasPrefix("volmix-")
            || uid.hasPrefix("CADefaultDeviceAggregate")
    }

    func refreshDevices() {
        let allInputs = CA.devices(scope: kAudioObjectPropertyScopeInput)
        outputDevices = CA.devices(scope: kAudioObjectPropertyScopeOutput).filter { !Self.isInternal($0.id) }
        let outputs = outputDevices.compactMap { d in CA.deviceUID(d.id).map { Route(uid: $0, name: d.name) } }
        if outputs != routableOutputs { routableOutputs = outputs }
        inputDevices = allInputs.filter { !Self.isInternal($0.id) }
        currentInputID = (try? CA.defaultInputDevice()) ?? AudioDeviceID(kAudioObjectUnknown)
        let virtualMic = allInputs.first { CA.deviceUID($0.id) == MicDenoiser.micUID }?.id
        watchVirtualMic(virtualMic)
        meeting.virtualMic = virtualMic
        meeting.refreshMic(device: currentInputID)
        let present = Set(outputDevices.compactMap { CA.deviceUID($0.id).flatMap(BluetoothAudio.address(fromUID:)) })
        refreshBluetoothHeadsets(present: present)
    }

    /// Fila só das consultas ao Bluetooth, que são bloqueantes.
    private static let bluetoothQueue = DispatchQueue(label: "volmix.bluetooth", qos: .utility)
    private var headsetLookupRunning = false
    /// Pedido mais novo que chegou com uma consulta ainda em andamento.
    private var pendingHeadsetPresent: Set<String>?

    /// Lista os fones pareados fora da thread principal: com o Bluetooth do Mac fora do ar a consulta
    /// pode levar minutos, e na thread principal isso segurava a abertura do app e o menu.
    /// Uma consulta por vez; se chegar outro pedido no meio, só o mais novo roda depois.
    private func refreshBluetoothHeadsets(present: Set<String>) {
        guard !headsetLookupRunning else { pendingHeadsetPresent = present; return }
        headsetLookupRunning = true
        Self.bluetoothQueue.async { [weak self] in
            let found = BluetoothAudio.pairedHeadsets(excluding: present)
            Task { @MainActor in
                guard let self else { return }
                self.headsetLookupRunning = false
                if let next = self.pendingHeadsetPresent {
                    self.pendingHeadsetPresent = nil
                    self.refreshBluetoothHeadsets(present: next)
                } else {
                    self.bluetoothHeadsets = found
                }
            }
        }
    }

    /// Conecta um fone Bluetooth pareado e, quando ele aparecer no Core Audio, vira a saída padrão.
    func connectBluetooth(_ headset: BluetoothAudio.Headset) {
        guard connectingAddress == nil else { return }
        connectingAddress = headset.address
        lastError = nil
        Task { @MainActor in
            defer { connectingAddress = nil; refreshDevices() }
            // 1ª tentativa: só abre a conexão. 2ª: se já havia link sem áudio, reconecta.
            for reconnect in [false, true] {
                let address = headset.address
                _ = await Task.detached { BluetoothAudio.connect(address: address, reconnect: reconnect) }.value
                if let device = await waitForOutputDevice(address: address, timeout: 8) {
                    selectOutput(device)
                    return
                }
            }
            lastError = String(localized: "Não foi possível conectar \(headset.name).")
        }
    }

    private func waitForOutputDevice(address: String, timeout: TimeInterval) async -> AudioDeviceID? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let match = CA.devices(scope: kAudioObjectPropertyScopeOutput).first {
                CA.deviceUID($0.id).flatMap(BluetoothAudio.address(fromUID:)) == address
            }
            if let match { return match.id }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    private func updateOutputDevice() {
        guard let device = try? CA.defaultOutputDevice(), device != kAudioObjectUnknown else {
            outputUID = nil; outputName = ""; currentOutputID = AudioDeviceID(kAudioObjectUnknown)
            meeting.outputChanged(uid: nil)
            return
        }
        currentOutputID = device
        outputUID = CA.deviceUID(device)
        outputName = CA.deviceName(device) ?? ""
        meeting.outputChanged(uid: outputUID)
    }

    /// Avisa na hora em que algum app abre ou fecha o microfone virtual, sem esperar o timer de 2 s.
    private var watchedVirtualMic: AudioDeviceID?
    private func watchVirtualMic(_ device: AudioDeviceID?) {
        guard let device, device != watchedVirtualMic else { return }
        watchedVirtualMic = device
        var addr = CA.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectAddPropertyListenerBlock(device, &addr, .main) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func installListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)

        var outAddr = CA.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(system, &outAddr, .main) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                // Trocou fone/alto-falante: os taps que seguem a saída padrão são refeitos no novo dispositivo
                // (o sync compara a saída de cada um); os de apps com saída própria continuam onde estão.
                self.updateOutputDevice()
                self.refreshDevices()
                self.refresh()
            }
        }

        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var addr = CA.address(selector)
            AudioObjectAddPropertyListenerBlock(system, &addr, .main) { [weak self] _, _ in
                Task { @MainActor in
                    // Um dispositivo que entra ou sai pode ser a saída escolhida para algum app.
                    self?.refreshDevices()
                    self?.refresh()
                }
            }
        }

        var procAddr = CA.address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(system, &procAddr, .main) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func persist() {
        defaults.set(gains.mapValues { Double($0) }, forKey: "gains")
        defaults.set(Array(muted), forKey: "muted")
        defaults.set(routes.mapValues { ["uid": $0.uid, "name": $0.name] }, forKey: "routes")
    }
}
