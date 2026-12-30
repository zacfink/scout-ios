import AVFoundation
import FoundationModels
import PhotosUI
import Security
import Speech
import SwiftData
import SwiftUI

// Phone -> Tailscale -> Mac listener (listener/listener.py) -> headless Claude in ~/Notes.
// Every exchange is also kept on the phone (SwiftData = SQLite) for history and stats.

@main
struct ScoutApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
            .modelContainer(for: Chat.self)
    }
}

@Model
final class Chat {
    var ts: Date
    var q: String
    var answer: String
    var ok: Bool
    var ms: Int
    var sessionId: String?
    var mode: String  // voice | text | offline (answered on the phone, never sent to the Mac)
    // Task-aware replies (all optional so SwiftData's lightweight migration keeps old history).
    var kind: String?         // answer | question | confirm; nil = answer
    var optionsText: String?  // question: tap-able replies, one per line
    var actionId: String?     // confirm: what POST /confirm runs
    var actionSummary: String?
    var actionTask: String?   // confirm: full instruction shown on the card ("What it'll do")
    var actionState: String?  // confirm: done | cancelled | expired once acted on
    var viaText: String?      // models that made the answer, one per line (listener's `via`)
    var options: [String] { optionsText?.split(separator: "\n").map(String.init) ?? [] }
    /// Confirm card state: acted on, or past the listener's 30 min expiry.
    var cardState: String? { actionState ?? (ts.timeIntervalSinceNow < -1800 ? "expired" : nil) }
    func fill(_ r: AskReply) {
        answer = r.ok == 1 ? r.answer : (r.error ?? "Something went wrong")
        ok = r.ok == 1; ms = r.ms; sessionId = r.session_id
        kind = r.kind; optionsText = r.options?.joined(separator: "\n")
        actionId = r.action?.id; actionSummary = r.action?.summary; actionTask = r.action?.task
        viaText = r.via?.joined(separator: "\n")
    }
    /// Meta-line label: "Sonnet + Neon"; the mode when the listener didn't say.
    var viaLabel: String {
        if mode == "offline" { return "Apple (on-device)" }
        let v = viaText?.split(separator: "\n").map(String.init) ?? []
        return v.isEmpty ? mode : v.map(prettyModel).joined(separator: " + ")
    }
    init(q: String, answer: String, ok: Bool, ms: Int, sessionId: String?, mode: String) {
        ts = .now; self.q = q; self.answer = answer; self.ok = ok; self.ms = ms
        self.sessionId = sessionId; self.mode = mode
    }
    /// Sent, no answer yet. Survives closing the app; sync() fills it from the Mac's log.
    /// After 6 min (request timeout is up to 320s, plus listener time) it counts as lost.
    /// An on-phone answer can't be recovered later, so it gives up after 90s (the model itself is capped at 60s).
    var pending: Bool { !ok && answer.isEmpty && ts.timeIntervalSinceNow > (mode == "offline" ? -90 : -360) }
}

// MARK: - Keychain token storage

enum TokenStore {
    private static let service = Bundle.main.bundleIdentifier ?? "ca.zacfinkelstein.scout"
    private static let account = "listener-token"
    private static let legacyKey = "token"

    static func load() -> String {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let value = String(data: data, encoding: .utf8) {
            return value
        }
        // One-way migration from @AppStorage("token") so existing installs keep working.
        if let legacy = UserDefaults.standard.string(forKey: legacyKey) {
            save(legacy)
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return legacy
        }
        if !defaultToken.isEmpty { save(defaultToken) }
        return defaultToken
    }

    static func save(_ token: String) {
        let data = Data(token.utf8)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let attrs: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            var add = query
            add[kSecValueData] = data
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

// MARK: - Network

struct Action: Decodable { let id: String; let summary: String; let task: String? }

func prettyModel(_ name: String) -> String {
    let k = name.lowercased()
    if k == "local" || k.hasPrefix("qwen") { return "Qwen (local)" }
    return ["sonnet": "Sonnet", "opus": "Opus", "neon": "Neon", "hydrogen": "Hydrogen", "ergo": "Ergo", "grok": "Grok",
            "luna": "Luna", "deepseek": "DeepSeek"][k] ?? name.capitalized
}

/// Reply from /ask and /confirm (and, decoded leniently, /history rows).
struct AskReply: Decodable {
    var answer: String
    var error: String?
    var session_id: String?
    var ms: Int
    var ok: Int
    var kind: String? = nil
    var options: [String]? = nil
    var action: Action? = nil
    var via: [String]? = nil
    var gone: Bool? = nil         // set locally: 4xx error (e.g. /confirm id expired or unknown)
    var unreachable: Bool? = nil  // set locally: request never got to the Mac
    var retryable: Bool? = nil    // set by listener: /confirm hit a transient/rate limit; action kept alive
}

struct Past: Decodable {
    let ts: Date
    let mode: String?
    let q: String
    let answer: String?
    let session_id: String?
    let ms: Int?
    let ok: Int
    let error: String?
    let kind: String?
    let options: [String]?
    let action: Action?
    let via: [String]?
    var reply: AskReply {
        AskReply(answer: answer ?? "", error: error ?? "Something went wrong", session_id: session_id, ms: ms ?? 0, ok: ok,
                 kind: kind, options: options, action: action, via: via)
    }
}

enum Listener {
    /// Is the Mac there at all? Any HTTP reply (even 401) counts; only no-connection/timeout means offline.
    static func reachable(server: String, token: String) async -> Bool {
        guard let url = URL(string: server + "/health") else { return true }  // bad URL: let ask() say so
        var req = URLRequest(url: url, timeoutInterval: 3)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return (try? await URLSession.shared.data(for: req)) != nil
    }

    static func history(server: String, token: String) async -> [Past] {
        guard let url = URL(string: server + "/history") else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        struct Reply: Decodable { let chats: [Past] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return [] }
        return (try? decoder.decode(Reply.self, from: data))?.chats ?? []
    }

    static func ask(_ q: String, mode: String, session: String?, images: [Data] = [], server: String, token: String) async -> AskReply {
        var body: [String: Any] = ["q": q, "source": "iphone", "mode": mode]
        if let session { body["session_id"] = session }
        if !images.isEmpty { body["images"] = images.map { $0.base64EncodedString() } }
        return await post("/ask", body, timeout: images.isEmpty ? 260 : 320, session: session, server: server, token: token)
    }

    /// POST that answers like /ask. Connection dropped mid-reply -> ok 0, no error: still pending.
    static func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 260, session: String?,
                     server: String, token: String) async -> AskReply {
        let start = Date()
        func fail(_ msg: String) -> AskReply {
            AskReply(answer: "", error: msg, session_id: session, ms: Int(Date().timeIntervalSince(start) * 1000), ok: 0)
        }
        guard let url = URL(string: server + path) else { return fail("Bad server URL") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { return fail("Token rejected. Check Settings.") }
            if let r = try? JSONDecoder().decode(AskReply.self, from: data) { return r }
            struct Err: Decodable { let error: String }
            var r = fail((try? JSONDecoder().decode(Err.self, from: data))?.error ?? "Odd reply from the Mac")
            r.gone = (400..<500).contains(code)
            return r
        } catch let e as URLError where [.networkConnectionLost, .cancelled, .timedOut].contains(e.code) {
            return AskReply(answer: "", error: nil, session_id: session, ms: 0, ok: 0)  // still pending
        } catch {
            var r = fail("Can't reach the Mac. Is Tailscale on and the Mac awake? (\(error.localizedDescription))")
            r.unreachable = true
            return r
        }
    }
}

// MARK: - Mac offline: Apple's on-device model

enum Phone {
    /// Answers on the phone when the Mac can't be reached. Returns (text, ok).
    static func answer(_ q: String) async -> (String, Bool) {
        guard case .available = SystemLanguageModel.default.availability else {
            return ("Mac offline and Apple Intelligence isn't available.", false)
        }
        return await withTaskGroup(of: (String, Bool).self) { g in
            g.addTask {
                let session = LanguageModelSession(instructions: """
                    You are Scout, an assistant running on this iPhone because the owner's Mac is offline. You can't see their \
                    notes, calendar, email or files; say so briefly if asked about them. Be concise.
                    """)
                do { return (try await session.respond(to: q).content, true) }
                catch { return ("Mac offline, and the on-phone model failed: \(error.localizedDescription)", false) }
            }
            g.addTask {
                try? await Task.sleep(for: .seconds(60))
                return ("Mac offline, and the on-phone model didn't answer in time.", false)
            }
            let first = await g.next() ?? ("", false)
            g.cancelAll()
            return first
        }
    }
}

// MARK: - Push-to-talk speech in, speech out

@MainActor
final class Voice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var listening = false
    @Published var heard = ""
    @Published var problem: String?  // e.g. mic/speech permission denied
    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var finished = false  // recognizer delivered its final result (or gave up)
    private let synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        synth.delegate = self
        // A call or Siri takes the mic: stop listening (releasing the button still sends what was heard).
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self, self.listening else { return }
                self.request?.endAudio(); self.stopEngine()
            }
        }
    }

    func authorize() {
        SFSpeechRecognizer.requestAuthorization { _ in }
        AVAudioApplication.requestRecordPermission { _ in }
    }

    func start() {
        guard !listening else { return }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized, AVAudioApplication.shared.recordPermission == .granted else {
            problem = "Scout needs Microphone and Speech Recognition access. Turn them on in Settings › Apps › Scout."
            return
        }
        problem = nil
        synth.stopSpeaking(at: .immediate)
        heard = ""
        finished = false
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setActive(true)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        request = req
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buf, _ in req.append(buf) }
        task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let done = error != nil || result?.isFinal == true
            Task { @MainActor in
                guard let self, self.request === req else { return }  // a late callback from an older recording
                if let text { self.heard = text }
                if done {
                    self.finished = true
                    if self.listening { self.stopEngine() }  // recognizer failed mid-listen: stop the mic
                }
            }
        }
        engine.prepare()
        do { try engine.start(); listening = true } catch { stopEngine(); problem = "Couldn't start the microphone." }
    }

    /// Stops listening and returns the transcript once the recognizer has flushed its last words (500ms cap).
    func stop() async -> String {
        if listening {
            request?.endAudio()
            stopEngine()
            task?.finish()
            for _ in 0..<10 where !finished { try? await Task.sleep(for: .milliseconds(50)) }
        }
        task = nil; request = nil
        release()
        return heard.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stopEngine() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        listening = false
    }

    func say(_ text: String) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        synth.speak(u)
    }

    func hush() { synth.stopSpeaking(at: .immediate) }

    /// Hand the audio back so your music resumes.
    private func release() {
        guard !listening, !synth.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { Task { @MainActor in release() } }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { Task { @MainActor in release() } }
}

// MARK: - UI

// Design D (mockups/style.html, "D calmer"): dark first, light from D's light tokens.
extension Color {
    init(hex: UInt32) { self.init(red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255) }
    static func dl(_ dark: UInt32, _ light: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(Color(hex: dark)) : UIColor(Color(hex: light)) })
    }
}

enum D {
    static let bg = Color.dl(0x0b0c0e, 0xffffff), tile2 = Color.dl(0x14161a, 0xf5f6f7), line = Color.dl(0x242830, 0xe3e5e8)
    static let ink = Color.dl(0xf2f3f5, 0x0a0a0a), muted = Color.dl(0x9aa0a8, 0x5a5f66), dim = Color.dl(0x6b717a, 0x8a9097)
    static let body = Color.dl(0xd4d7dc, 0x5a5f66), warn = Color.dl(0xffb86b, 0xc2410c)
    static let chip = Color.dl(0xc9c6ff, 0x3a35ff), chipLine = Color.dl(0x3a3550, 0xb0aef8)
    static let onRainbow = Color.dl(0x0b0c0e, 0xffffff)  // text on a rainbow (dark) / accent (light) fill
    static func display(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font { .custom("Space Grotesk", size: size).weight(weight) }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font { .system(size: size, weight: weight, design: .monospaced) }
}

/// D's rainbow in dark mode; light mode uses D's light accent instead.
struct Rainbow: ShapeStyle {
    func resolve(in env: EnvironmentValues) -> some ShapeStyle {
        env.colorScheme == .dark
            ? AnyShapeStyle(LinearGradient(colors: [Color(hex: 0x8f8bff), Color(hex: 0xff7ad9), Color(hex: 0xffb86b)], startPoint: .leading, endPoint: .trailing))
            : AnyShapeStyle(Color(hex: 0x3a35ff))
    }
}

/// A dot that pulses while `on` (title dot while busy, Thinking row).
struct PulseDot<S: ShapeStyle>: View {
    let on: Bool
    let fill: S
    let size: CGFloat
    var body: some View {
        Circle().fill(fill).frame(width: size, height: size)
            .phaseAnimator(on ? [false, true] : [false]) { v, p in v.scaleEffect(p ? 0.55 : 1).opacity(p ? 0.45 : 1) }
                animation: { _ in .easeInOut(duration: 0.55) }
    }
}

struct ContentView: View {
    @Environment(\.modelContext) private var db
    @Environment(\.scenePhase) private var phase
    @Query(sort: \Chat.ts) private var chats: [Chat]
    @StateObject private var voice = Voice()
    @AppStorage("server") private var server = defaultServer
    @State private var token = TokenStore.load()
    @AppStorage("session") private var session = ""
    @AppStorage("speak") private var speak = true
    @AppStorage("newChatAt") private var newChatAt = 0.0  // replies to chats sent before this don't restore the session
    @State private var typed = ""
    @FocusState private var typing: Bool  // keyboard up: the mic hides to give the chat room
    @State private var thinking = false
    @State private var showSettings = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var photos: [Data] = []  // JPEGs ready to send with the next message
    @State private var loadingPhotos = false
    @State private var tick = Date.now  // bumped by the poll loop so "Thinking…" expires on time, not on the next redraw
    private var busy: Bool { thinking || chats.last?.pending == true }

    var body: some View {
        let _ = tick
        VStack(spacing: 0) {
                HStack(alignment: .bottom, spacing: 0) {
                    Text("Scout").font(D.display(38)).kerning(-1.6).foregroundStyle(D.ink)
                    PulseDot(on: busy, fill: Rainbow(), size: 10).padding(.leading, 3).padding(.bottom, 9)
                    Spacer()
                    HStack(spacing: 24) {
                        Button { session = ""; newChatAt = Date.now.timeIntervalSince1970; voice.hush() } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel("New chat")
                        Button { showSettings = true } label: { Image(systemName: "gearshape") }
                            .accessibilityLabel("Settings")
                    }
                    .font(.system(size: 20)).foregroundStyle(D.ink).padding(.bottom, 9)
                }
                .padding(.horizontal, 20).padding(.top, 2)
                StatsBar(chats: chats)
                ScrollViewReader { proxy in
                    ScrollView {
                        // Plain VStack: capped at 100 turns, and lazy height estimates made scrollTo land in blank space.
                        VStack(alignment: .leading, spacing: 0) {
                            let shown = Array(chats.suffix(100))
                            ForEach(Array(shown.enumerated()), id: \.element.id) { i, chat in
                                if newChatAt > 0, chat.ts.timeIntervalSince1970 >= newChatAt,
                                   i > 0, shown[i - 1].ts.timeIntervalSince1970 < newChatAt { NewChatDivider() }
                                Bubble(chat: chat, pending: chat.pending, latest: i == shown.count - 1,
                                       next: i + 1 < shown.count ? shown[i + 1].q : nil, busy: busy,
                                       onOption: { send($0, mode: "text") }, onConfirm: confirm, onCancel: cancel)
                                    .id(chat.id)
                            }
                            if newChatAt > 0, let last = shown.last, last.ts.timeIntervalSince1970 < newChatAt { NewChatDivider() }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding(.horizontal, 20).padding(.bottom, 14)
                    }
                    .defaultScrollAnchor(.bottom, for: .initialOffset)  // open at the latest message (only on open: .bottom alone kept long answers pinned to their end)
                    .scrollDismissesKeyboard(.immediately)
                    .clipped()  // chat was sliding up under the stats row
                    .accessibilityIdentifier("chat")
                    .onChange(of: chats.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
                    // Answer landed: show it from its start (a short one ends up fully in view, a long one reads top-down).
                    // Short wait so the lazy stack has measured the new answer before scrolling to its top.
                    .onChange(of: chats.last?.answer) { _, _ in
                        Task { try? await Task.sleep(for: .milliseconds(150)); withAnimation { proxy.scrollTo(chats.last?.id, anchor: .top) } }
                    }
                    .onChange(of: newChatAt) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
                    .onAppear { proxy.scrollTo("bottom") }
                    // Keyboard up: jump to the latest message once it has finished sliding in, so it isn't left cut off behind the text box.
                    .onChange(of: typing) { _, on in if on { Task { try? await Task.sleep(for: .milliseconds(350)); withAnimation { proxy.scrollTo("bottom") } } } }
                }
                if let problem = voice.problem {
                    Text(problem).font(.callout).foregroundStyle(.red).padding(.horizontal, 20)
                } else if voice.listening || !voice.heard.isEmpty && busy {
                    Text(voice.heard.isEmpty ? "Listening…" : voice.heard)
                        .font(.callout).foregroundStyle(D.muted).padding(.horizontal, 20).padding(.bottom, 6)
                }
                // D composer: a hairline (rainbow while typing), photo button, big field, send arrow once there's something to send.
                VStack(alignment: .leading, spacing: 8) {
                    Rectangle().fill(typing ? AnyShapeStyle(Rainbow()) : AnyShapeStyle(D.line)).frame(height: 1)
                    if loadingPhotos || !photos.isEmpty {
                        HStack(spacing: 6) {
                            if loadingPhotos {
                                ProgressView().controlSize(.mini)
                                Text("Loading photos…")
                            } else {
                                Label("\(photos.count) photo\(photos.count == 1 ? "" : "s") attached", systemImage: "photo")
                            }
                            Button { photos = []; picked = [] } label: { Image(systemName: "xmark.circle.fill") }
                                .accessibilityLabel("Remove")
                        }
                        .font(D.mono(11.5)).foregroundStyle(D.muted)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .overlay(Capsule().strokeBorder(D.line))
                    }
                    HStack(alignment: .bottom, spacing: 12) {
                        PhotosPicker(selection: $picked, maxSelectionCount: 4, matching: .images) {
                            Image(systemName: "photo").font(.system(size: 20)).foregroundStyle(D.muted).padding(.bottom, 3)
                        }
                        .accessibilityLabel("Send photos")
                        .task(id: picked) {  // a new pick cancels the old load
                            loadingPhotos = !picked.isEmpty
                            let out = await jpegs(picked)
                            guard !Task.isCancelled else { return }
                            photos = out; loadingPhotos = false
                        }
                        TextField("", text: $typed, prompt: Text("Type instead").foregroundStyle(D.dim), axis: .vertical)
                            .font(D.display(19, .medium)).foregroundStyle(D.ink)
                            .lineLimit(1...5)
                            .focused($typing)
                            .onChange(of: typed) { _, t in if t.hasSuffix("\n") { typed.removeLast(); send(typed, mode: "text") } }  // Return sends
                        if !typed.isEmpty || !photos.isEmpty || loadingPhotos {
                            let off = busy || loadingPhotos
                            Button { send(typed, mode: "text") } label: {
                                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(D.onRainbow)
                                    .frame(width: 32, height: 32).background(Circle().fill(Rainbow()))
                            }
                            .opacity(off ? 0.4 : 1)
                            .disabled(off)
                            .accessibilityLabel("Send")
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 20).padding(.bottom, 6)
                .animation(.easeOut(duration: 0.2), value: typing)
                .contentShape(Rectangle())
                .onTapGesture { typing = true }  // tap anywhere on the composer to type
                if !typing {
                    TalkButton(listening: voice.listening, thinking: busy) {
                        voice.start()
                    } onRelease: {
                        Task { let q = await voice.stop(); send(q, mode: "voice") }
                    }
                    .padding(.top, 8).padding(.bottom, 2)
                }
            }
            .background(D.bg.ignoresSafeArea())
            .tint(Color.dl(0x6f6bff, 0x3a35ff))  // D accent: caret and system controls
            .sheet(isPresented: $showSettings) {
                Form {
                    Section("Mac listener (Tailscale)") {
                        TextField("Server", text: $server).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        SecureField("Token", text: $token)
                        Button("Paste token") { token = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? token }
                    }
                    Toggle("Read answers aloud", isOn: $speak)
                    Section { Text("Conversation: \(session.isEmpty ? "new" : String(session.prefix(8)))").foregroundStyle(.secondary) }
                }
                .presentationDetents([.medium])
            }
            .onAppear { voice.authorize() }
            .onChange(of: token) { _, newValue in TokenStore.save(newValue) }
            // Haptics: a tap when a message goes out or New chat starts, success/error buzz when the answer lands,
            // a warning tap when Scout wants a go-ahead.
            .sensoryFeedback(.impact(weight: .light), trigger: thinking) { _, now in now }
            .sensoryFeedback(.impact(weight: .medium), trigger: newChatAt)
            .sensoryFeedback(trigger: chats.last?.answer) { old, new in
                guard old == "", let new, !new.isEmpty, let last = chats.last else { return nil }  // pending -> answered only
                return !last.ok ? .error : last.kind == "confirm" ? .warning : .success
            }
            .task(id: [phase == .active, chats.contains(where: \.pending)]) {
                // On open, and every 3s while a reply is still out (e.g. the app was closed mid-reply).
                // The sync after the last pending one expires is the final look for a late answer.
                while phase == .active, !Task.isCancelled {
                    await sync()
                    guard chats.contains(where: \.pending) else { break }
                    try? await Task.sleep(for: .seconds(3))
                    tick = .now
                }
            }
    }

    /// Pulls the Mac's log: restores missing chats and fills in answers that arrived after the app closed.
    private func sync() async {
        let past = await Listener.history(server: server, token: token)
        guard !past.isEmpty else { return }
        let all = (try? db.fetch(FetchDescriptor<Chat>())) ?? []
        var changed = false
        for p in past {
            let sent = p.ts.addingTimeInterval(-Double(p.ms ?? 0) / 1000)  // the Mac stamps completion time
            let q = p.q.hasPrefix("\u{2705} ") ? "✓ " + p.q.dropFirst(2) : p.q  // the Mac logs a confirmed task as "✅ summary"
            // ponytail: matched on text + send time (30s slack); a request id would be exact.
            let local = all.first { $0.mode != "offline" && $0.q == q && abs($0.ts.timeIntervalSince(sent)) < 30 }
            if let c = local {
                guard !c.ok, p.ok == 1 || c.pending else { continue }
                let wasPending = c.pending
                c.fill(p.reply)
                changed = true
                if let s = p.session_id, p.ok == 1, c.ts.timeIntervalSince1970 >= newChatAt { session = s }
                // The POST was dropped and this poll recovered the answer: speak it now (send() won't, it's no longer pending).
                if wasPending { landed(c, voiceMode: c.mode == "voice") }
            } else {
                let c = Chat(q: q, answer: "", ok: false, ms: 0, sessionId: nil, mode: p.mode ?? "text")
                c.fill(p.reply)
                c.ts = sent
                db.insert(c)
                changed = true
            }
        }
        if changed { try? db.save() }
    }

    /// An answer just arrived for a chat that was waiting: speak it if it was asked by voice, prompt for input if needed.
    private func landed(_ c: Chat, voiceMode: Bool) {
        if voiceMode, speak, phase == .active {
            let cue = c.kind == "confirm" ? " Want me to do it?" : c.kind == "question" && !c.options.isEmpty ? " Tap an answer or tell me." : ""
            voice.say(c.answer + cue)
        }
        if c.kind == "question", c.options.isEmpty, !voiceMode { typing = true }  // voice keeps the mic up instead
    }

    private func send(_ text: String, mode: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = photos
        guard !text.isEmpty || !images.isEmpty, !busy, !loadingPhotos else { return }
        voice.problem = nil
        // Same label the Mac logs ("text 📷"), so sync() matches it instead of adding a duplicate.
        let q = images.isEmpty ? text : (text.isEmpty ? "" : text + " ") + String(repeating: "📷", count: images.count)
        typed = ""; photos = []; picked = []
        thinking = true
        // Saved before the request goes out, so closing the app never loses the message.
        let chat = Chat(q: q, answer: "", ok: false, ms: 0, sessionId: nil, mode: mode)
        db.insert(chat)
        try? db.save()
        Task {
            guard await Listener.reachable(server: server, token: token) else { return await offline(chat, text, images: images, mode: mode) }
            let r = await Listener.ask(text, mode: mode, session: session.isEmpty ? nil : session, images: images, server: server, token: token)
            finish(chat, r, voiceMode: mode == "voice")
        }
    }

    private func finish(_ chat: Chat, _ r: AskReply, voiceMode: Bool) {
        thinking = false
        voice.heard = ""
        // Connection dropped: leave it pending, sync() picks the answer up from the Mac's log.
        guard r.ok == 1 || r.error != nil, chat.pending else { return }
        chat.fill(r)
        try? db.save()
        if let s = r.session_id, r.ok == 1, chat.ts.timeIntervalSince1970 >= newChatAt { session = s }
        landed(chat, voiceMode: voiceMode)  // typed questions get read, not spoken
    }

    /// Mac unreachable: answer with Apple's on-device model. Stays on the phone (mode "offline"), out of the stats.
    private func offline(_ chat: Chat, _ text: String, images: [Data], mode: String) async {
        chat.mode = "offline"
        try? db.save()  // so a kill mid-answer gives up after 90s, not 6 min
        let start = Date()
        let (answer, ok) = images.isEmpty ? await Phone.answer(text) : ("Mac offline. Photos need the Mac.", false)
        chat.answer = answer; chat.ok = ok; chat.ms = Int(Date().timeIntervalSince(start) * 1000)
        try? db.save()
        thinking = false
        voice.heard = ""
        landed(chat, voiceMode: mode == "voice")
    }

    /// "Do it" on a confirm card: the Mac runs the task with full permissions; the result is a new exchange.
    private func confirm(_ c: Chat) {
        guard let id = c.actionId, c.cardState == nil || c.cardState == "retry", !busy else { return }
        c.actionState = "done"
        let voiceMode = c.mode == "voice"
        let chat = Chat(q: "✓ " + (c.actionSummary ?? "Do it"), answer: "", ok: false, ms: 0, sessionId: nil, mode: voiceMode ? "voice" : "text")
        db.insert(chat)
        try? db.save()
        thinking = true
        let sid = c.sessionId ?? session
        Task {
            let r = await Listener.post("/confirm", ["id": id, "session": sid], timeout: 320, session: sid, server: server, token: token)
            if r.gone == true { c.actionState = "expired" }
            if r.unreachable == true || r.retryable == true { c.actionState = "retry" }  // kept alive on the Mac: let him retry
            finish(chat, r, voiceMode: voiceMode)
        }
    }

    private func cancel(_ c: Chat) {
        guard let id = c.actionId, c.cardState == nil || c.cardState == "retry" else { return }
        c.actionState = "cancelled"
        try? db.save()
        Task { _ = await Listener.post("/cancel", ["id": id], timeout: 15, session: nil, server: server, token: token) }
    }
}

/// Picked photos -> JPEGs at most 1600 px on the long side (never upscaled), so a few fit in one request.
/// Free function, so the decode and resize run off the main actor.
func jpegs(_ items: [PhotosPickerItem]) async -> [Data] {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1  // pixels, not points: the default (screen scale) made photos 3x too big
    var out: [Data] = []
    for item in items {
        guard !Task.isCancelled else { break }
        guard let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) else { continue }
        let scale = min(1, 1600 / max(img.size.width, img.size.height))
        let size = CGSize(width: (img.size.width * scale).rounded(), height: (img.size.height * scale).rounded())
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        if let jpg = small.jpegData(compressionQuality: 0.7) { out.append(jpg) }
    }
    return out
}

struct TalkButton: View {
    let listening: Bool
    let thinking: Bool
    let onPress: () -> Void
    let onRelease: () -> Void
    @State private var down = false

    var body: some View {
        // D: an ink "Hold to talk" pill that turns rainbow while held.
        HStack(spacing: 9) {
            Image(systemName: listening ? "waveform" : "mic.fill").font(.system(size: 19, weight: .semibold))
            Text(listening ? "Listening" : "Hold to talk").font(.system(size: 15, weight: .semibold))
        }
        .foregroundStyle(listening ? D.onRainbow : D.bg)
        .padding(.horizontal, 26).frame(height: 56)
        .background { Capsule().fill(listening ? AnyShapeStyle(Rainbow()) : AnyShapeStyle(D.ink)) }
        .opacity(thinking && !listening ? 0.45 : 1)
        .scaleEffect(down ? 1.06 : 1)
        .animation(.spring(duration: 0.25), value: down)
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !down && !thinking { down = true; onPress() } }
            .onEnded { _ in if down { down = false; onRelease() } })
        // VoiceOver can't hold: double-tap starts, double-tap again stops and sends.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(down ? "Stop and send" : "Start talking")
        .accessibilityHint("Hold to talk")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if down { down = false; onRelease() } else if !thinking { down = true; onPress() }
        }
            .sensoryFeedback(.impact, trigger: down)
    }
}

/// D chat turn: no bubbles. "YOU" + your question in display type, then Scout's answer as plain text.
struct Bubble: View {
    let chat: Chat
    let pending: Bool
    let latest: Bool     // question chips are live only on the newest reply
    let next: String?    // the following question: shows which chip you picked
    let busy: Bool
    let onOption: (String) -> Void
    let onConfirm: (Chat) -> Void
    let onCancel: (Chat) -> Void

    private var answer: AttributedString {
        // AttributedString, not LocalizedStringKey: "85% and" was read as a format specifier; keeps line breaks.
        var s = (try? AttributedString(markdown: chat.answer, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(chat.answer)
        for r in s.runs.filter({ $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }).map(\.range) { s[r].foregroundColor = D.ink }
        return s
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("YOU").font(D.mono(10.5)).kerning(0.8).foregroundStyle(D.dim).padding(.bottom, 5)
            Text(chat.q).font(D.display(21)).kerning(-0.6).foregroundStyle(D.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            if pending {
                ThinkingRow(since: chat.ts).padding(.top, 10)
            } else {
                if chat.mode == "offline" {
                    Text("📱 Mac offline · on-phone model").font(D.mono(12, .semibold)).foregroundStyle(D.warn).padding(.top, 12)
                }
                Text(chat.answer.isEmpty ? AttributedString("No reply received.") : answer)
                    .font(.system(size: 16)).lineSpacing(4)
                    .foregroundStyle(chat.ok ? D.body : Color.red)
                    .padding(.top, chat.mode == "offline" ? 6 : 10)
                    .textSelection(.enabled)
            }
            let picked = next.flatMap { chat.options.contains($0) ? $0 : nil }
            if chat.ok, chat.kind == "question", !chat.options.isEmpty, latest || picked != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(chat.options, id: \.self) { o in
                            Button { if picked == nil { onOption(o) } } label: {
                                Text(o).font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(o == picked ? D.onRainbow : D.chip)
                                    .padding(.horizontal, 13).padding(.vertical, 7)
                                    .background { if o == picked { Capsule().fill(Rainbow()) } }
                                    .overlay { if o != picked { Capsule().strokeBorder(D.chipLine) } }
                            }
                            .buttonStyle(.plain)
                            .opacity(picked != nil && o != picked ? 0.38 : 1)
                            .disabled(busy || picked != nil && o != picked)  // .disabled would fade the picked one too
                        }
                    }
                }
                .padding(.top, 12)
            }
            if chat.ok, chat.kind == "confirm", chat.actionId != nil {
                ConfirmCard(chat: chat, busy: busy, onConfirm: onConfirm, onCancel: onCancel).padding(.top, 14)
            }
            HStack {
                Text("\(chat.ts.formatted(date: .omitted, time: .shortened)) · \(String(format: "%.1f", Double(chat.ms) / 1000))s · \(chat.viaLabel)")
                Spacer()
                if chat.ok {
                    // Share sheet: AirDrop is the first row.
                    ShareLink(item: chat.answer) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Share answer")
                }
            }
            .font(D.mono(11.5)).foregroundStyle(D.dim).padding(.top, 10)
        }
        .padding(.top, 22)
    }
}

/// Muted pulsing dot + "Thinking…" + seconds since sent.
struct ThinkingRow: View {
    let since: Date
    var body: some View {
        HStack(spacing: 9) {
            PulseDot(on: true, fill: D.muted, size: 8)
            Text("Thinking…").font(.system(size: 16)).foregroundStyle(D.muted)
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text("\(max(0, Int(ctx.date.timeIntervalSince(since))))s").font(D.mono(11.5)).foregroundStyle(D.dim)
            }
        }
    }
}

/// What Scout wants to do, with Do it / Cancel; after either it shows the final state and can't be tapped again.
struct ConfirmCard: View {
    let chat: Chat
    let busy: Bool
    let onConfirm: (Chat) -> Void
    let onCancel: (Chat) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("NEEDS YOUR OK").font(D.mono(11)).kerning(0.6).foregroundStyle(D.dim).padding(.bottom, 6)
            Text(chat.actionSummary ?? "").font(D.display(19)).kerning(-0.4).foregroundStyle(D.ink)
            if let task = chat.actionTask, !task.isEmpty {
                Text("What it'll do").font(D.mono(11)).kerning(0.4).foregroundStyle(D.dim).padding(.top, 10).padding(.bottom, 3)
                Text(task).font(.system(size: 13.5)).lineSpacing(3).foregroundStyle(D.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Group {
                switch chat.cardState {
                case "done": Label("Done", systemImage: "checkmark.circle")
                case "cancelled": Label("Cancelled", systemImage: "xmark.circle")
                case "expired": Label("Expired", systemImage: "clock")
                default:
                    HStack(spacing: 8) {
                        Button { onCancel(chat) } label: {
                            Text("Cancel").frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
                                .foregroundStyle(D.ink).overlay(Capsule().strokeBorder(D.line))
                        }
                        Button { onConfirm(chat) } label: {
                            Text(chat.cardState == "retry" ? "Retry" : "Do it").frame(maxWidth: .infinity, minHeight: 44).contentShape(Capsule())
                                .foregroundStyle(D.onRainbow).background(Capsule().fill(Rainbow()))
                        }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .buttonStyle(.plain)
                    .opacity(busy ? 0.45 : 1)
                    .disabled(busy)
                }
            }
            .font(D.mono(13, .semibold)).foregroundStyle(D.dim)
            .padding(.top, 14)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(D.tile2, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(D.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("confirm-card")
    }
}

struct NewChatDivider: View {
    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(D.line).frame(height: 1)
            Text("NEW CHAT").font(D.mono(11.5)).kerning(0.9).foregroundStyle(D.dim).fixedSize()
            Rectangle().fill(D.line).frame(height: 1)
        }
        .padding(.top, 24).padding(.bottom, 2)
        .accessibilityElement(children: .combine)
    }
}

struct StatsBar: View {
    let chats: [Chat]
    var body: some View {
        // On-phone (offline) answers stay out of the Mac's ok% / speed numbers.
        let today = chats.filter { !$0.pending && $0.mode != "offline" && Calendar.current.isDateInToday($0.ts) }
        let ok = today.isEmpty ? 0 : today.filter(\.ok).count * 100 / today.count
        let avg = today.isEmpty ? 0 : Double(today.map(\.ms).reduce(0, +)) / Double(today.count) / 1000
        VStack(spacing: 10) {
            HStack(spacing: 16) {
                stat("\(today.count)", "Today")
                stat("\(ok)%", "ok")
                stat(String(format: "%.1fs", avg), "avg")
                stat("\(chats.count)", "All")
                Spacer()
            }
            Rectangle().fill(D.line).frame(height: 1)
        }
        .padding(.horizontal, 20).padding(.top, 4)
    }

    private func stat(_ n: String, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(n).font(D.display(15)).foregroundStyle(D.ink)
            Text(label.uppercased()).font(D.mono(11)).kerning(0.6).foregroundStyle(D.dim)
        }
        .accessibilityElement(children: .combine)
    }
}
