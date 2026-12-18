import Foundation

/// A leased VM from `fetch_vms`.
struct MuseVM: Equatable, Sendable {
    var vmURL: String
    var vmAuthToken: String
    var vmName: String
    var vmID: String
    var isDefault: Bool

    /// The VM id a session names for this entry: its `vm_id`, else the
    /// first host label of its `vm_url` (letters, digits, dashes only).
    /// A VM's name is never an id. Empty: no session can name it.
    var sessionID: String {
        if !vmID.isEmpty { return vmID }
        guard let schemeEnd = vmURL.range(of: "://") else { return "" }
        let host = vmURL[schemeEnd.upperBound...]
        guard let dot = host.firstIndex(of: ".") else { return "" }
        let label = String(host[..<dot])
        let valid = !label.isEmpty && label.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
        }
        return valid ? label : ""
    }
}

/// Client for the Muse device API: leased VM lookup, token refresh, wake
/// (`muse_api.py`).
///
/// Redirect policy, as in the reference: requests carrying a token follow
/// at most five redirects, each within the origin (scheme, host, port);
/// a POST only on 307/308. Any other redirect fails the request, which
/// callers retry and never take for a rejected token.
///
/// UNVERIFIED: the reference restricts which API hosts pairing may name
/// (`server_hosts.py`, outside the sources read for this port). Here an
/// `api_url_v2` is accepted only if it is https; the exact allowlist
/// still needs to be ported. See docs/TRANSPORT-STATUS.md.
final class MuseAPIClient: NSObject, @unchecked Sendable {
    static let apiBase = "https://api.muse.ai"
    static let fetchPath = "/fetch_vms"
    static let refreshPath = "/device_token/refresh"
    static let wakePath = "/vm/wake"
    static let maxRedirects = 5
    /// Status used when a request went out and no usable answer came back.
    static let noAnswer = 0

    private var session: URLSession!
    private let redirectLock = NSLock()
    private var redirectsFollowed: [Int: Int] = [:]

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    /// The URL API paths are appended to: `api_url_v2`, or the Muse API.
    /// `api_url` is ignored (only older firmware reads it, adding `/hatch`).
    static func apiRoot(apiURLv2: String = "") -> String {
        var candidate = apiURLv2
        if !candidate.isEmpty, URL(string: candidate)?.scheme != "https" {
            candidate = ""
        }
        let root = candidate.isEmpty ? apiBase : candidate
        return root.hasSuffix("/") ? String(root.dropLast()) : root
    }

    static func userAgent() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return "irodori-iphone/\(version) (iOS) Swift"
    }

    // MARK: fetch_vms

    /// Leased VMs for the device token, plus the HTTP status if one
    /// arrived (`nil` when no HTTP response was obtained). A 401 means
    /// the device token was rejected; a `nil` status is a transport
    /// failure worth retrying.
    func fetchVMs(accessToken: String, root: String) async -> (vms: [MuseVM], status: Int?) {
        guard let url = URL(string: root + Self.fetchPath) else { return ([], nil) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        request.setValue(Self.userAgent(), forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            guard let status, (200..<300).contains(status) else {
                return ([], status)
            }
            let json = try JSONValue.parse(data)
            guard let object = json.objectValue else { return ([], status) }
            if object["error_title"]?.stringValue != nil
                || object["backend_error_code"]?.stringValue != nil {
                return ([], status)
            }
            guard let vmList = object["vm_list"]?.arrayValue else { return ([], status) }
            var vms: [MuseVM] = []
            for entry in vmList {
                guard let fields = entry.objectValue else { continue }
                let vmURL = fields["vm_ws_url"]?.stringValue ?? fields["vm_url"]?.stringValue ?? ""
                let vmToken = fields["vm_auth_token"]?.stringValue ?? ""
                guard !vmURL.isEmpty, !vmToken.isEmpty else { continue }
                vms.append(MuseVM(
                    vmURL: vmURL,
                    vmAuthToken: vmToken,
                    vmName: fields["vm_name"]?.stringValue ?? "",
                    vmID: fields["vm_id"]?.stringValue ?? "",
                    isDefault: fields["default"]?.boolValue ?? false))
            }
            return (vms, status)
        } catch {
            return ([], nil)
        }
    }

    // MARK: Token refresh

    /// Whether a refresh that ended with `status` and no tokens may still
    /// have rotated the pair on the server (the server takes the previous
    /// refresh token once, never two behind).
    static func mayHaveRotated(status: Int?) -> Bool {
        guard let status else { return false }
        if (300..<500).contains(status) || status == 503 { return false }
        return status == noAnswer || status >= 500
    }

    /// Rotate the device token pair with the refresh token. One attempt:
    /// a request that may have reached the API is never sent again here,
    /// as each one the server takes rotates the pair. The access token is
    /// never presented. Returns the new pair and the status that ended
    /// the attempt (`nil`: never reached the API whole; `noAnswer`: went
    /// out, no usable answer).
    ///
    /// WARNING: the reference journals each rotation (`.rotation.json`)
    /// and retries on a schedule so a lost answer cannot strand the
    /// pairing. That journal is NOT ported yet; calling this casually
    /// risks losing the pairing after two lost answers. See
    /// docs/TRANSPORT-STATUS.md.
    func refreshDeviceToken(
        refreshToken: String, deviceID: String, root: String, sdkToken: String?
    ) async -> (tokens: (access: String, refresh: String)?, status: Int?) {
        guard let url = URL(string: root + Self.refreshPath) else { return (nil, nil) }
        // Apps hand over refresh tokens that already carry the
        // hatch_refresh: prefix; doubling it makes the server reject it.
        let rawRefresh = refreshToken.split(separator: ":").last.map(String.init) ?? refreshToken
        var body: [String: JSONValue] = ["device_id": .string(deviceID)]
        if let sdkToken, !sdkToken.isEmpty {
            body["sdk_token"] = .string(sdkToken)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer hatch_refresh:\(rawRefresh)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent(), forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONValue.object(body).serializedData()
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? Self.noAnswer
            guard (200..<300).contains(status) else { return (nil, status) }
            var json = try JSONValue.parse(data)
            if let payload = json["payload"].objectValue {
                json = .object(payload)
            }
            guard let access = json.string("access_token"), !access.isEmpty,
                  let refresh = json.string("refresh_token"), !refresh.isEmpty
            else { return (nil, Self.noAnswer) }
            return ((access, refresh), 200)
        } catch let error as URLError where error.code == .cannotConnectToHost
            || error.code == .dnsLookupFailed || error.code == .notConnectedToInternet
            || error.code == .secureConnectionFailed {
            // Never reached the API whole.
            return (nil, nil)
        } catch {
            return (nil, Self.noAnswer)
        }
    }

    // MARK: VM wake

    /// Ask the Muse API to start a suspended VM. Returns the HTTP status
    /// (`nil`: no response) and, on 429/503, its Retry-After in seconds.
    /// Never throws; no answer says anything about the device token.
    func wakeVM(accessToken: String, vmID: String, root: String) async
        -> (status: Int?, retryAfter: TimeInterval?)
    {
        guard let url = URL(string: root + Self.wakePath) else { return (nil, nil) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent(), forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONValue.object(["vm_id": .string(vmID)]).serializedData()
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return (nil, nil) }
            if http.statusCode == 429 || http.statusCode == 503 {
                return (http.statusCode, Self.retryAfterSeconds(
                    http.value(forHTTPHeaderField: "Retry-After"),
                    date: http.value(forHTTPHeaderField: "Date")))
            }
            return (http.statusCode, nil)
        } catch {
            return (nil, nil)
        }
    }

    /// A Retry-After header in either form, as seconds from now (capped
    /// at a day). Delta-seconds, or an HTTP-date counted from the
    /// response's own Date header when it has one.
    static func retryAfterSeconds(_ value: String?, date: String?) -> TimeInterval? {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy({ $0.isNumber && $0.isASCII }) {
            let digits = trimmed.drop(while: { $0 == "0" })
            if digits.count > 6 { return 86400 }
            return min(TimeInterval(Int(digits) ?? 0), 86400)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let at = formatter.date(from: trimmed) else { return nil }
        let base = date.flatMap { formatter.date(from: $0) } ?? Date()
        return min(max(at.timeIntervalSince(base), 0), 86400)
    }

    /// True when `target` has `url`'s scheme, host and port.
    static func sameOrigin(_ url: URL, _ target: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int)? {
            guard let scheme = url.scheme?.lowercased(),
                  ["http", "ws", "https", "wss"].contains(scheme),
                  let host = url.host?.lowercased(), !host.isEmpty,
                  url.user == nil
            else { return nil }
            let defaultPort = (scheme == "https" || scheme == "wss") ? 443 : 80
            return (scheme, host, url.port ?? defaultPort)
        }
        guard let here = origin(url), let there = origin(target) else { return false }
        return here == there
    }
}

extension MuseAPIClient: URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Repeat a request at a redirect's target only within its origin:
        // a GET follows any redirect there, a POST only 307/308, for at
        // most five redirects. Anything else ends with the 3xx response
        // itself (completionHandler(nil)), a failure worth retrying,
        // never a rejected token.
        guard let originalURL = task.originalRequest?.url,
              let targetURL = request.url,
              Self.sameOrigin(originalURL, targetURL)
        else {
            completionHandler(nil)
            return
        }
        let method = task.originalRequest?.httpMethod ?? "GET"
        if method != "GET", response.statusCode != 307, response.statusCode != 308 {
            completionHandler(nil)
            return
        }
        redirectLock.lock()
        let followed = redirectsFollowed[task.taskIdentifier, default: 0]
        if followed >= Self.maxRedirects {
            redirectLock.unlock()
            completionHandler(nil)
            return
        }
        redirectsFollowed[task.taskIdentifier] = followed + 1
        redirectLock.unlock()
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        redirectLock.lock()
        redirectsFollowed[task.taskIdentifier] = nil
        redirectLock.unlock()
    }
}
