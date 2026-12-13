import SwiftUI
import Security
import WebKit

// Opt-in local credential storage. No credential data enters the USB exchange,
// app preferences, network logs, or the document archive.
@MainActor final class CampusUniversityAccount: ObservableObject {
    static let shared = CampusUniversityAccount()
    private struct Credentials: Codable { let username: String; let password: String }
    private static let service = "de.lecturestream.university-login"
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: "TUM",
         kSecAttrSynchronizable as String: false]
    }
    @Published private(set) var remembered = false
    @Published private(set) var username = ""
    private init() { updateState() }
    private func read() -> Credentials? {
        var query = Self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }
    private func updateState() {
        let saved = read()
        remembered = saved != nil
        username = saved?.username ?? ""
    }
    func save(username: String, password: String) throws {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else { throw AccountError.invalid }
        let bytes = try JSONEncoder().encode(Credentials(username: user, password: password))
        var status = SecItemUpdate(Self.query as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.query
            item[kSecValueData as String] = bytes
            #if os(iOS)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            #endif
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AccountError.keychain(status) }
        updateState()
    }
    func forget() throws {
        let status = SecItemDelete(Self.query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountError.keychain(status) }
        updateState()
    }
    private enum AccountError: LocalizedError {
        case invalid, keychain(OSStatus)
        var errorDescription: String? {
            switch self {
            case .invalid: return "Enter your university username and password."
            case .keychain(let status): return "Keychain operation failed (\(status))."
            }
        }
    }

    // Only the two documented TUM identity-provider origins, never arbitrary
    // tum.de or lrz.de subdomains. Unknown pages are shown for manual sign-in.
    static func trustedIdentityPage(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              ["login.tum.de", "tumidp.lrz.de"].contains(url.host?.lowercased() ?? ""),
              url.path.hasPrefix("/idp/profile/") else { return false }
        return true
    }
    // Returns true only if a single recognized password form was submitted.
    // Arguments are passed via WebKit's structured API, not interpolated into JS.
    func submitOfficialLogin(in webView: WKWebView) async -> Bool {
        guard Self.trustedIdentityPage(webView.url), let credentials = read() else { return false }
        let script = #"""
        if (window !== window.top || location.protocol !== 'https:' ||
            !['login.tum.de','tumidp.lrz.de'].includes(location.hostname) ||
            (location.port && location.port !== '443') ||
            !location.pathname.startsWith('/idp/profile/')) return false;
        const visible = el => !el.disabled && !el.readOnly && el.getClientRects().length > 0;
        const passwords = Array.from(document.querySelectorAll('input[type="password"]')).filter(visible);
        if (passwords.length !== 1) return false;
        const p = passwords[0], form = p.form;
        if (!form || form.method.toLowerCase() !== 'post') return false;
        if (document.querySelector('input[autocomplete="one-time-code"], input[name*="otp" i], input[name*="captcha" i], iframe[src*="captcha" i]')) return false;
        const named = Array.from(form.querySelectorAll('input[name="j_username"], input[name="username"], input[autocomplete="username"], input[id="username"], input[id="j_username"]')).filter(visible);
        const u = named.length ? named : Array.from(form.querySelectorAll('input[type="text"], input[type="email"], input:not([type])')).filter(visible);
        if (u.length !== 1 || !['text','email'].includes(u[0].type)) return false;
        const action = new URL(form.action, location.href);
        if (action.origin !== location.origin || !action.pathname.startsWith('/idp/profile/')) return false;
        if (form.target && form.target !== '_self') return false;
        const buttons = Array.from(form.querySelectorAll('button[type="submit"],input[type="submit"],button:not([type])')).filter(visible);
        // TUM's current form offers LOGIN and PASSKEY side by side.
        // Select the password login only; never activate a passkey control.
        const label = b => (b.value || b.innerText || b.textContent || b.getAttribute('aria-label') || '').trim().toLowerCase();
        const passwordButtons = buttons.filter(b => !/passkey|webauthn|security key/i.test([label(b), b.name, b.id].join(' ')));
        const explicit = passwordButtons.filter(b => /^(login|anmelden|sign in|log in)$/.test(label(b)));
        const proceed = passwordButtons.filter(b => b.name === '_eventId_proceed');
        const submit = explicit.length === 1 ? explicit[0] : proceed.length === 1 ? proceed[0] : passwordButtons.length === 1 ? passwordButtons[0] : null;
        if (!submit) return false;
        if (submit.hasAttribute('formaction')) {
            const target = new URL(submit.getAttribute('formaction'), location.href);
            if (target.origin !== location.origin || !target.pathname.startsWith('/idp/profile/')) return false;
        }
        if (submit.hasAttribute('formmethod') && submit.formMethod.toLowerCase() !== 'post') return false;
        if (submit.hasAttribute('formtarget') && submit.formTarget !== '_self') return false;
        if (p.value || (u[0].value && u[0].value !== username)) return false;
        const setValue = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
        setValue.call(u[0], username); setValue.call(p, password);
        for (const field of [u[0], p]) {
            field.dispatchEvent(new Event('input', {bubbles:true}));
            field.dispatchEvent(new Event('change', {bubbles:true}));
        }
        form.requestSubmit(submit);
        return true;
        """#
        do {
            let result = try await webView.callAsyncJavaScript(script,
                arguments: ["username": credentials.username, "password": credentials.password],
                in: nil, contentWorld: .defaultClient)
            return result as? Bool == true
        } catch { return false }
    }
}

struct CampusUniversityAccountCard: View {
    @ObservedObject private var account = CampusUniversityAccount.shared
    @State private var editing = false
    @State private var username = ""
    @State private var password = ""
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("University account", systemImage: "lock.shield").font(.headline)
            if account.remembered && !editing {
                Label("Automatic sign-in enabled", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text(account.username).font(.subheadline)
                HStack {
                    Button("Change credentials") { username = account.username; password = ""; editing = true }
                    Button("Forget credentials", role: .destructive) {
                        do { try account.forget(); password = ""; username = ""; error = nil }
                        catch { self.error = error.localizedDescription }
                    }
                }
            } else {
                TextField("TUM username", text: $username).textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.username)
                    #endif
                SecureField("Password", text: $password).textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .textContentType(.password)
                    #endif
                HStack {
                    Button("Save & enable automatic sign-in") {
                        do { try account.save(username: username, password: password); password = ""; editing = false; error = nil }
                        catch { self.error = error.localizedDescription }
                    }.buttonStyle(.borderedProminent).disabled(username.isEmpty || password.isEmpty)
                    if editing { Button("Cancel") { editing = false; password = ""; error = nil } }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            Text("Optional. Stored in this device's Apple Keychain; sent only to the official TUM sign-in form. Manual verification may still be required.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .onDisappear { password = "" }
    }
}
