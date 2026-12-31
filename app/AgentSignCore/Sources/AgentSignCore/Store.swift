import Foundation

/// Shared state in the App Group, so the app and both extensions see the same relays and pins.
/// Only the app writes the relays. The content extension also trusts hosts and approves access, so
/// these changes hold a lock (`update`).
public enum Store {
    /// The App Group (AGENT_SIGN_APP_GROUP). The build writes it into each target's Info.plist.
    public static var appGroup: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentSignAppGroup") as? String) ?? ""
    }
    /// For tests: other defaults.
    static var testDefaults: UserDefaults?
    private static var defaults: UserDefaults? { testDefaults ?? UserDefaults(suiteName: appGroup) }

    /// For tests: another folder.
    static var testFolder: URL?
    /// The folder for the history and the lock. With no App Group, as in a build with no team, each
    /// process has its own.
    static var folder: URL? {
        if testFolder != nil || testDefaults != nil { return testFolder }
        if !appGroup.isEmpty, let u = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) { return u }
        #if os(iOS)
        return try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        #else
        return nil
        #endif
    }

    /// A read-modify-write that no other process can undo. It throws, and changes nothing, when the
    /// folder cannot be read, as before the first unlock after a start.
    private static func update<T>(_ body: () throws -> T) throws -> T {
        guard let folder else { return try body() }
        return try FileLock.with(folder.appendingPathComponent("store.lock")) {
            // The other process sees a change only after it reached the system.
            defaults?.synchronize()
            defer { defaults?.synchronize() }
            return try body()
        }
    }

    private static func get<T: Decodable>(_ key: String, _ type: T.Type) -> T? {
        guard let d = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private static func set<T: Encodable>(_ key: String, _ value: T) {
        defaults?.set(try? JSONEncoder().encode(value), forKey: key)
    }

    // MARK: Relays

    public static var relays: [Relay] {
        get { get("relays", [Relay].self) ?? [] }
        set { set("relays", newValue) }
    }

    /// The relays, or nil when they cannot be read, as before the first unlock after a start. Nil
    /// also when no relay was ever paired.
    static func readRelays() -> [Relay]? { get("relays", [Relay].self) }

    public static func relay(rk: String) -> Relay? { relays.first { $0.rk == rk } }

    public static func save(_ r: Relay) {
        var all = relays.filter { $0.rk != r.rk && $0.url != r.url }
        all.append(r)
        relays = all.sorted { $0.name < $1.name }
    }

    public static func forget(_ r: Relay) {
        relays = relays.filter { $0.rk != r.rk }
        try? updateRecords { $0[r.rk] = nil }
    }

    /// Marks whether a relay still lacks this device's current key set. It reads the stored relay
    /// again, so a relay forgotten in the meantime does not come back.
    public static func setKeysStale(_ stale: Bool, rk: String) {
        guard var r = relay(rk: rk), (r.keysStale == true) != stale else { return }
        r.keysStale = stale ? true : nil
        save(r)
    }

    // MARK: Relay records

    /// What this device remembers about each relay, by rk.
    public static var relayRecords: [String: RelayRecord] { Self.get("relayRecords", [String: RelayRecord].self) ?? [:] }

    private static func updateRecords(_ change: (inout [String: RelayRecord]) -> Void) throws {
        try update {
            var all = relayRecords
            change(&all)
            set("relayRecords", all)
        }
    }

    private static func note(_ rk: String, _ change: (inout RelayRecord) -> Void) {
        // A call that was under way must not bring back a relay that the owner removed.
        guard relay(rk: rk) != nil else { return }
        let old = relayRecords[rk] ?? RelayRecord()
        var new = old
        change(&new)
        guard new.isNews(after: old) else { return }
        try? updateRecords { change(&$0[rk, default: RelayRecord()]) }
    }

    /// The relay gave a good answer. Writes only what is news, so each poll can call it.
    public static func noteAnswer(_ rk: String, at now: Date = Date()) { note(rk) { $0.answered(at: now) } }
    /// `answered`: the last good answer that the caller knows. The stored one can be a minute older.
    public static func noteFault(_ rk: String, _ error: Error, answered: Date? = nil, at now: Date = Date()) {
        note(rk) {
            if let answered, answered > $0.lastAnswer ?? .distantPast { $0.lastAnswer = answered }
            $0.failed(error, at: now)
        }
    }
    /// Whether the relay lacks something now. The first time stays until it does not.
    static func noteMissing(_ what: WritableKeyPath<RelayRecord, Date?>, _ missing: Bool, rk: String, at now: Date) {
        note(rk) { $0[keyPath: what] = missing ? $0[keyPath: what] ?? now : nil }
    }
    /// A program asked through this relay. Only the first time counts.
    static func noteRequest(_ rk: String, at now: Date) { note(rk) { $0.firstRequest = $0.firstRequest ?? now } }

    /// The relay took this key list.
    public static func noteSentKeys(_ rk: String, _ keys: [String: String]) {
        guard relay(rk: rk) != nil else { return }
        try? updateRecords { $0[rk, default: RelayRecord()].sentKeys = keys }
    }

    // MARK: Trusted hosts

    public static var hosts: TrustedHosts {
        TrustedHosts(names: get("hostPins", [String: String].self) ?? [:], facts: get("hostPinsInfo", [String: TrustedHosts.Fact].self) ?? [:])
    }

    private static func updateHosts(_ change: (inout TrustedHosts) -> Void) throws {
        try update {
            var h = hosts
            change(&h)
            set("hostPins", h.names)
            set("hostPinsInfo", h.facts)
        }
    }

    /// Host key fingerprint to the owner's name for the host. To change one, use `trust`,
    /// `renameHost` or `removeHosts`: they hold the lock from the read to the write.
    public static var hostPins: [String: String] {
        get { hosts.names }
        set { try? updateHosts { $0.setNames(newValue) } }
    }

    /// `name`: as the owner typed it. `relay`: whose request it was trusted on.
    public static func trust(_ fingerprint: String, as name: String, relay: String?) throws {
        let name = try TrustedHosts.typedName(name)
        try updateHosts { $0.trust(fingerprint, as: name, relay: relay) }
        log(.trusted, name)
    }

    public static func renameHost(_ fingerprints: [String], to name: String) throws {
        let name = try TrustedHosts.typedName(name)
        try updateHosts { $0.rename(fingerprints, to: name) }
    }

    public static func removeHosts(_ fingerprints: [String]) throws {
        var names: Set<String> = []
        try updateHosts {
            for fp in fingerprints { if let n = $0.names[fp] { names.insert(n) } }
            $0.remove(fingerprints)
        }
        for n in names.sorted() { log(.removedHost, n) }
    }

    // MARK: SSH access

    /// The access that this device approved and that still takes new logins.
    public static func openAccess(now: Date = Date()) -> [OpenAccess] { OpenAccess.open(get("openAccess", [OpenAccess].self) ?? [], now: now) }

    /// Only after the relay confirmed the approval.
    public static func addAccess(_ a: OpenAccess, now: Date = Date()) throws {
        try update { set("openAccess", OpenAccess.adding(a, to: get("openAccess", [OpenAccess].self) ?? [], now: now)) }
    }

    // MARK: This device

    /// The name that the owner gave this device for the relays. Nil: none yet.
    public static var deviceName: String? { defaults?.string(forKey: "deviceName") }

    public static func setDeviceName(_ text: String) throws {
        guard let name = DeviceName.typed(text) else { throw DeskKeyRules.Refusal(DeviceName.refusal) }
        defaults?.set(name, forKey: "deviceName")
    }

    /// The old name `keyBiometry` can hold values of the notification card. Nothing reads it.
    private static let keyStates = "keyStates"
    private static var keyBiometry: [String: String] { Self.get(keyStates, [String: String].self) ?? [:] }

    /// The value of a key that refused to sign. No set of faces has it.
    private static let dead = "dead"

    /// The key was made now, or it signed now, so it works with the faces that are set up now.
    public static func noteKeyWorks(_ name: String) {
        guard let now = Biometry.state else {
            // The notification card does not know the faces, but it knows that the key is not dead.
            if keyBiometry[name] == dead { forgetKeyState(name) }
            return
        }
        guard keyBiometry[name] != now else { return }
        try? update { set(keyStates, keyBiometry.merging([name: now]) { $1 }) }
    }

    /// The key refused to sign, because Face ID was set up again. A record can miss that, for example when it began
    /// after the change.
    public static func noteKeyDead(_ name: String) {
        guard keyBiometry[name] != dead else { return }
        try? update { set(keyStates, keyBiometry.merging([name: dead]) { $1 }) }
    }

    /// Starts the record of keys that have none, or one of another system version. A later change then shows. It says
    /// nothing about now. A change that shows now stays as `dead`, so a good signature in the notification card can
    /// take it away.
    public static func startKeyStates(_ names: [String]) {
        guard let now = Biometry.state else { return }
        func new() -> [String: String] {
            let kept = keyBiometry
            let other = names.filter { kept[$0] != now && kept[$0] != dead }
            return Dictionary(other.map { ($0, Biometry.changed(kept[$0], now: now) ? dead : now) }) { $1 }
        }
        guard !new().isEmpty else { return }
        try? update { set(keyStates, keyBiometry.merging(new()) { $1 }) }
    }

    public static func forgetKeyState(_ name: String) {
        guard keyBiometry[name] != nil else { return }
        try? update { set(keyStates, keyBiometry.filter { $0.key != name }) }
    }

    /// The keys that stopped working because Face ID was set up again. A key with no record is not
    /// one of them.
    public static func deadKeys(_ names: [String]) -> [String] {
        let kept = keyBiometry
        guard names.contains(where: { kept[$0] != nil }) else { return [] }
        let now = Biometry.state
        return names.filter { kept[$0] == dead || Biometry.changed(kept[$0], now: now) }
    }

    // MARK: From the notification card to the app

    /// The page that a link on the notification card opens. iOS does not tell the app which link it
    /// was.
    public enum Page: String, Codable, Sendable { case request, trust, unexpected }

    private struct Target: Codable {
        var rid, rk: String
        var page: Page
        var at: Date
    }

    /// The extension writes it before it opens the app.
    public static func setTarget(_ page: Page, rid: String, rk: String, now: Date = Date()) {
        set("target", Target(rid: rid, rk: rk, page: page, at: now))
        defaults?.synchronize()
    }

    /// Takes the target away, and gives its page. Nil: none, one for another request, or an old one.
    public static func takeTarget(rid: String, rk: String, now: Date = Date()) -> Page? {
        defaults?.synchronize()
        let t = get("target", Target.self)
        defaults?.removeObject(forKey: "target")
        guard let t, t.rid == rid, t.rk == rk, (0...30).contains(now.timeIntervalSince(t.at)) else { return nil }
        return t.page
    }

    // MARK: Setup

    /// Nil: this version never started here.
    public static var setup: SetupState? {
        get { get("setup", SetupState.self) }
        set { set("setup", newValue) }
    }

    /// The new keys that no server and no GitHub knows yet, by name. The owner says when one is installed.
    public static var keysToInstall: [String] {
        get { get("keysToInstall", [String].self) ?? [] }
        set { set("keysToInstall", newValue) }
    }

    /// Opens the setup on a new iPhone. An install that has keys or a relay already does not need it.
    public static func startSetup(hasKeys: Bool) {
        if setup == nil { setup = SetupState(isOpen: !hasKeys && relays.isEmpty) }
    }

    /// The key that a replacement still has to delete, by key name (`Keys.create`).
    static var replacedKeys: [String: Data] {
        get { get("replacedKeys", [String: Data].self) ?? [:] }
        set { set("replacedKeys", newValue) }
    }

    // MARK: Push token

    /// One list for each path: a yes to the push service is no yes to give the relay the push address.
    private static func choicesKey(_ path: BannerPath) -> String { path == .direct ? "bannerChoices" : "gatewayChoices" }
    private static func bannerChoices(_ path: BannerPath) -> [String: Bool] { Self.get(choicesKey(path), [String: Bool].self) ?? [:] }

    /// The owner's answer: may this relay send banners to this iPhone? Nil: not asked yet. A relay
    /// that got the push address before there was a question keeps it.
    public static func banners(_ rk: String, by path: BannerPath = .direct) -> Bool? {
        if let choice = bannerChoices(path)[rk] { return choice }
        guard path == .direct else { return nil }
        return pushSent(rk)?.token.isEmpty == false || olderTokenSent[rk]?.isEmpty == false ? true : nil
    }

    /// Nil: the owner must be asked again.
    static func setBanners(_ on: Bool?, _ rk: String, by path: BannerPath = .direct) {
        // `setPushSent` changes the same list from another thread. Without the lock, it could undo a no.
        pushLock.withLock { keepBanners(on, rk, by: path) }
    }

    /// Call it with `pushLock`.
    private static func keepBanners(_ on: Bool?, _ rk: String, by path: BannerPath) {
        var all = bannerChoices(path)
        guard all[rk] != on else { return }
        all[rk] = on
        set(choicesKey(path), all)
    }

    /// The token that iOS gave this build. Nil when it is from a build for the other push
    /// environment, or from before the environment was kept: iOS gives it again at each start.
    public static var apnsToken: String? {
        get { defaults?.string(forKey: "apnsTokenEnv") == apnsEnv ? defaults?.string(forKey: "apnsToken") : nil }
        set {
            defaults?.set(newValue, forKey: "apnsToken")
            defaults?.set(apnsEnv, forKey: "apnsTokenEnv")
        }
    }

    private static let pushLock = NSLock()
    private static var pushMarks: [String: Int] = [:]

    /// Changes each time the record of a relay is cleared.
    static func pushMark(_ rk: String) -> Int { pushLock.withLock { pushMarks[rk] ?? 0 } }

    /// What each relay last received, so the app sends it again only when something changes. Nil
    /// also when an older app ran after this one: it sent the token alone.
    static func pushSent(_ rk: String) -> PushSent? {
        olderTokenSent[rk] == nil ? get("pushSent.\(rk)", PushSent.self) : nil
    }

    /// `mark`: from before the call to the relay. A pairing that ended during the call cleared the
    /// record and the address on the relay, so the call no longer counts.
    static func setPushSent(_ s: PushSent?, _ rk: String, mark: Int? = nil) {
        pushLock.withLock {
            if let mark, mark != pushMarks[rk] ?? 0 { return }
            // A relay that had the address before there was a question has only that as its yes. The new record can be
            // without it, for example while the relay tries the push service.
            if s != nil, bannerChoices(.direct)[rk] == nil, banners(rk) == true { keepBanners(true, rk, by: .direct) }
            // An older app that comes back must send its token again: that takes the key off the relay.
            if olderTokenSent[rk] != nil { olderTokenSent[rk] = nil }
            if let s {
                set("pushSent.\(rk)", s)
            } else {
                pushMarks[rk, default: 0] += 1
                defaults?.removeObject(forKey: "pushSent.\(rk)")
            }
        }
    }

    /// The record of apps from before notification keys: the token that each relay has, by rk.
    private static var olderTokenSent: [String: String] {
        get { get("tokenSent", [String: String].self) ?? [:] }
        set { set("tokenSent", newValue) }
    }

    /// For tests: another environment.
    static var testAPNSEnv: String?
    /// "development" for Xcode builds, "production" for TestFlight. The build sets AgentSignAPNSEnv.
    public static var apnsEnv: String {
        testAPNSEnv ?? (Bundle.main.object(forInfoDictionaryKey: "AgentSignAPNSEnv") as? String) ?? "development"
    }

    /// The channel that Apple named for a build. Only the last build is kept.
    static func channel(build: String) -> String? { get("appChannel", [String: String].self)?[build] }
    static func setChannel(_ c: String, build: String) { set("appChannel", [build: c]) }

    /// The build that asked iOS for the age range. Never the range.
    static var ageAsked: String? {
        get { get("ageAsked", String.self) }
        set { set("ageAsked", newValue) }
    }

    /// The steps of the significant change that are done on this iPhone. Never who agreed.
    private static var changeSteps: [String] { Self.get("changeSteps", [String].self) ?? [] }
    private static func name(_ s: SignificantChange.Step) -> String { "\(SignificantChange.version) \(s.rawValue)" }
    static func isDone(_ s: SignificantChange.Step) -> Bool { changeSteps.contains(name(s)) }
    static func setDone(_ s: SignificantChange.Step, _ on: Bool) {
        guard isDone(s) != on else { return }
        set("changeSteps", on ? changeSteps + [name(s)] : changeSteps.filter { $0 != name(s) })
    }

    /// The owner said yes to the push service for a relay.
    static var wantsService: Bool { bannerChoices(.gateway).values.contains(true) }
    /// An answer of a parent came, and the app did not do yet what it says. The value: a parent had agreed before it.
    static var hadParent: Bool? {
        get { Self.get("hadParent", Bool.self) }
        set { if let newValue { set("hadParent", newValue) } else { defaults?.removeObject(forKey: "hadParent") } }
    }
    /// A parent agreed, and the app did not look yet who is here.
    static var parentAnswered: Bool {
        get { Self.get("parentAnswered", Bool.self) ?? false }
        set { if newValue != parentAnswered { set("parentAnswered", newValue) } }
    }
    /// Forgets each no to the push service, so that its question comes again.
    static func askAgainAboutService() { pushLock.withLock { set(choicesKey(.gateway), bannerChoices(.gateway).filter(\.value)) } }
    /// Forgets each yes to the push service. The next sync takes the ticket off the relay.
    static func forgetYesToService() { pushLock.withLock { set(choicesKey(.gateway), bannerChoices(.gateway).filter { !$0.value }) } }

    // MARK: History

    private static var historyFile: HistoryFile? { folder.map { HistoryFile($0.appendingPathComponent("history.json")) } }
    private static let cacheLock = NSLock()
    /// The app reads the history on every refresh.
    private static var cache: (url: URL, stamp: Date?, entries: [HistoryEntry])?

    /// What this device did, newest first.
    public static var entries: [HistoryEntry] {
        guard let file = historyFile else { return [] }
        moveOldLines(to: file)
        return cacheLock.withLock {
            let stamp = file.stamp
            if let c = cache, c.url == file.url, c.stamp == stamp { return c.entries }
            let new = file.entries()
            cache = (file.url, stamp, new)
            return new
        }
    }

    /// Versions before this one kept 100 lines of text, newest first. They go into the file once.
    /// An app that goes back to such a version starts a new list, and that one moves too.
    private static func moveOldLines(to file: HistoryFile) {
        guard defaults?.stringArray(forKey: "history")?.isEmpty == false else { return }
        try? update {
            guard let old = defaults?.stringArray(forKey: "history"), !old.isEmpty else { return }
            let now = Date()
            try file.add(old.reversed().map { HistoryEntry(date: now, .oldLine($0)) })
            defaults?.removeObject(forKey: "history")
        }
    }

    public static func add(_ entry: HistoryEntry) {
        guard let file = historyFile else { return }
        moveOldLines(to: file)
        try? file.add([entry])
    }

    public static func log(_ event: HistoryEntry.Event, _ name: String = "") { add(HistoryEntry(date: Date(), .event(event, name))) }

    /// A line of plain text with its time in it.
    public static func log(_ line: String) { add(HistoryEntry(date: Date(), .oldLine("\(stamp(Date())) \(line)"))) }

    /// The history as one line of text for each entry, newest first.
    public static var history: [String] {
        entries.map { e in
            let words = CardText.history(e)
            if case .oldLine = e.content { return words.title }
            return ([stamp(e.date) + " " + words.title] + [words.second].compactMap { $0 }).joined(separator: ": ")
        }
    }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "d MMM HH:mm:ss"
        return f.string(from: d)
    }

    // MARK: Checks

    public static func checkContext(now: Date = Date()) -> CheckContext {
        var blobs: [String: Data] = [:]
        for k in PhoneKey.signing { if let n = k.name, let b = Keys.publicKeyBlob(k) { blobs[n] = b } }
        let h = hosts
        return CheckContext(keyBlobs: blobs, hostPins: h.names, pinInfo: h.info, now: now)
    }

    /// Remembers when a trusted host names its key. Only after the owner approved the login.
    static func noteApproved(_ v: Review) {
        if let fp = v.newlyNamedHost { try? updateHosts { $0.noteNamed(fp) } }
    }
}
