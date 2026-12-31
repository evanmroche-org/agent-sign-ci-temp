#if os(macOS)
import AgentSignCore
import SwiftUI

/// The sheet over the settings of the iPhone app.
enum PhoneSheet: String, Identifiable {
    case addKey, sendAlone, removeKey
    var id: Self { self }
}

/// Which sheet is open. The settings window holds it, so that the page Updates can open one.
@MainActor
final class PhoneSheets: ObservableObject {
    @Published var open: PhoneSheet?
    init(_ open: PhoneSheet? = nil) { self.open = open }
}

/// How the iPhone gets a new version. No control here submits an app to the App Store.
struct PhoneSettings: View {
    let phone: PhoneWay
    let actions: DeskActions
    @ObservedObject var sheets: PhoneSheets
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    /// Why the last change did not work.
    @State private var problem: String?
    @State private var isBusy = false

    var body: some View {
        Section {
            if phone.readable {
                choice(true, "TestFlight", "This Mac sends each version to Apple.")
                choice(false, "Xcode", "Needs the cable or the same Wi-Fi.")
            } else {
                PhoneRow(SettingText("iPhone app", problem: "This Mac cannot read phone-delivery.json. Correct the file, or delete it.")) {
                    Button("Show in Finder") { actions.showUpdateFile(.delivery) }
                }
            }
        } header: {
            if phone.readable { Text("Update the iPhone app with").textRole(.groupHeader) }
        } footer: {
            if phone.readable, phone.testFlight {
                footer("Install it over the old app. If you delete that app first, its keys are lost.")
            }
        }
        .onAppear { actions.readPhone() }
        .sheet(item: $sheets.open) { sheet($0) }
        if phone.readable, phone.testFlight {
            Section {
                PhoneRow(SettingText("Upload key", phone.keyID)) {
                    if phone.keyID == nil {
                        Button("Add…") { sheets.open = .addKey }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent).accessibilityLabel("Add upload key")
                    } else {
                        Button { sheets.open = .removeKey } label: { Text("Remove…").foregroundStyle(Theme.Ink.danger) }
                    }
                }
                if let number = phone.appNumber {
                    SettingValue("App number", number)
                } else {
                    SettingText("App number", problem: "Put Apple’s number for the app as AGENT_SIGN_APPLE_ID in ~/.config/agent-sign/build.env.")
                }
                if phone.signing == nil { SettingValue("Signing", "Checking") } else if let signing { SettingText("Signing", problem: signing) }
                Toggle(isOn: Binding { phone.sendsAlone } set: { $0 ? (sheets.open = .sendAlone) : turnOff() }) {
                    way("Send without asking", needsKey).accessibilityHidden(true)
                }
                .accessibilityLabel(Text(verbatim: ["Send without asking", needsKey].compactMap { $0 }.joined(separator: ", ")))
                .tint(Theme.Switch.on)
                .disabled(phone.keyID == nil || isBusy)
                // The system draws a switch that is off for good almost like one that works.
                .opacity(phone.keyID == nil ? Theme.Opacity.notReady : 1)
                if let problem { FieldNote(problem, isError: true) }
            } header: {
                Text("App Store Connect").textRole(.groupHeader)
            }
        } else if let problem {
            Section { FieldNote(problem, isError: true) }
        }
    }

    private var needsKey: String? { phone.keyID == nil ? "Add an upload key first." : nil }

    /// What is wrong. Nil: nothing, or nobody looked yet.
    private var signing: String? {
        switch phone.signing {
        case nil, .ready?: return nil
        case .endsSoon(let d)?: return "It ends on \(ListTime(now: now(), locale: locale, timeZone: timeZone).shortDay(d)). Renew the certificate or the profile on Apple’s developer site."
        case .missing?: return "A certificate or a profile is missing or ended. Renew it on Apple’s developer site, and install it on this Mac."
        }
    }

    private func choice(_ testFlight: Bool, _ title: String, _ second: String) -> some View {
        RadioRow(isOn: phone.testFlight == testFlight, choose: { if phone.testFlight != testFlight { problem = actions.setTestFlight(testFlight) } }) { way(title, second) }
    }

    private func way(_ title: String, _ second: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title).textRole(.row)
            if let second { NameText(second).textRole(.note) }
        }
    }

    private func footer(_ text: String) -> some View {
        NameText(text).textRole(.note).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func turnOff() {
        isBusy = true
        Task { @MainActor in
            problem = await actions.setSendsAlone(false)
            isBusy = false
        }
    }

    @ViewBuilder private func sheet(_ s: PhoneSheet) -> some View {
        switch s {
        case .addKey: UploadKeySheet(phone: phone, add: actions.addUploadKey)
        case .sendAlone: SendAloneSheet(turnOn: { await actions.setSendsAlone(true) })
        case .removeKey: RemoveKeySheet(remove: actions.removeUploadKey)
        }
    }
}

/// A row with a button at its end.
private struct PhoneRow<Trailing: View>: View {
    private let text: SettingText
    private let trailing: Trailing

    init(_ text: SettingText, @ViewBuilder trailing: () -> Trailing) { (self.text, self.trailing) = (text, trailing()) }

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            text.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
            trailing
        }
    }
}

/// The owner reads this before the Mac sends versions alone. Another text needs another number in
/// `PhoneDelivery.consentText`, and then a new yes.
struct SendAloneSheet: View {
    static let texts = [
        "This Mac then sends each release that a trusted key signed to TestFlight, also a fresh copy before 90 days end. If TestFlight on the iPhone also installs with no tap, nobody looks at a new version any more. Leave one of the two off.",
        "A program that runs as you on this Mac could also use the key.",
    ]
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var isRunning = false
    let turnOn: @MainActor () async -> String?

    var body: some View {
        DeskSheet("Send new versions without asking?", Self.texts[0]) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                NameText(Self.texts[1]).textRole(.value)
                if let problem { FieldNote(problem, isError: true) }
            }
            SheetFooter {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isRunning)
                // Not the default button: Return must not agree to this.
                Button("Turn on") {
                    isRunning = true
                    Task { @MainActor in
                        problem = await turnOn()
                        isRunning = false
                        if problem == nil { dismiss() }
                    }
                }
                .disabled(isRunning)
            }
        }
    }
}

struct RemoveKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    let remove: @MainActor () -> String?

    var body: some View {
        DeskSheet("Remove the upload key?", "This Mac can then send no version. Revoke the key in App Store Connect too.") {
            if let problem { FieldNote(problem, isError: true) }
            SheetFooter {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    problem = remove()
                    if problem == nil { dismiss() }
                } label: {
                    Text("Remove").foregroundStyle(Theme.Ink.danger)
                }
            }
        }
    }
}
#endif
