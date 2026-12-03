import Foundation
import Network
import Security
import CommonCrypto

/// Uses Spacelift's CLI browser handshake, including the account's SAML/Okta login.
/// No browser cookies or passwords are read. Only an API-authenticated token is returned.
public struct SpaceliftBrowserLogin: Sendable {
    private let endpoint: URL
    private let session: URLSession?
    private let timeout: TimeInterval

    public init(endpoint: URL) {
        self.init(endpoint: endpoint, session: nil, timeout: 300)
    }

    init(endpoint: URL, session: URLSession?, timeout: TimeInterval) {
        self.endpoint = endpoint
        self.session = session
        self.timeout = timeout
    }

    public func signIn(openBrowser: @escaping @Sendable (URL) async -> Bool) async throws -> String {
        guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.path == "/graphql",
              endpoint.query == nil, endpoint.fragment == nil else {
            throw APIError.message("Spacelift requires an HTTPS account endpoint ending in /graphql, without credentials, query, or fragment.")
        }
        let callback = SpaceliftLoginCallback(endpoint: endpoint, session: session, timeout: timeout)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let token: String = try await withCheckedThrowingContinuation { continuation in
                callback.start(continuation: continuation, openBrowser: openBrowser)
            }
            try Task.checkCancellation()
            return token
        } onCancel: {
            callback.cancel()
        }
    }
}

private final class SpaceliftLoginCallback: @unchecked Sendable {
    private let queue = DispatchQueue(label: "PRMonitor.SpaceliftLogin")
    private let endpoint: URL
    private let session: URLSession
    private let ownsSession: Bool
    private let timeout: TimeInterval
    private var continuation: CheckedContinuation<String, Error>?
    private var listener: NWListener?
    private var privateKey: SecKey?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var deadlines: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var timeoutWork: DispatchWorkItem?
    private var browserTask: Task<Void, Never>?
    private var validationTask: Task<Void, Never>?
    private var finished = false
    private var cancelled = false
    private var port: UInt16 = 0

    init(endpoint: URL, session: URLSession?, timeout: TimeInterval) {
        self.endpoint = endpoint
        self.timeout = timeout
        self.ownsSession = session == nil
        // A redirect must never forward the callback credential to a different host.
        self.session = session ?? URLSession(configuration: .ephemeral, delegate: NoLoginRedirects(), delegateQueue: nil)
    }

    func start(continuation: CheckedContinuation<String, Error>,
               openBrowser: @escaping @Sendable (URL) async -> Bool) {
        queue.async {
            self.continuation = continuation
            guard !self.cancelled else { self.finish(.failure(CancellationError())); return }
            let deadline = DispatchWorkItem { self.finish(.failure(APIError.message("Spacelift sign-in timed out. Sign in again."))) }
            self.timeoutWork = deadline
            self.queue.asyncAfter(deadline: .now() + self.timeout, execute: deadline)
            do {
                // Security exports RSA public keys as PKCS#1. The CLI expects a PKIX
                // SubjectPublicKeyInfo inside a PEM block named RSA PUBLIC KEY.
                let key = try SpaceliftLoginCrypto.makePrivateKey()
                self.privateKey = key
                let publicPEM = try SpaceliftLoginCrypto.publicPEM(for: key)
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                let listener = try NWListener(using: parameters)
                self.listener = listener
                listener.newConnectionHandler = { self.accept($0) }
                listener.stateUpdateHandler = { state in
                    guard !self.finished else { return }
                    switch state {
                    case .ready:
                        guard let port = listener.port else {
                            self.finish(.failure(Self.localError)); return
                        }
                        self.port = port.rawValue
                        var url = URLComponents(url: self.endpoint, resolvingAgainstBaseURL: false)!
                        url.path = "/cli_login"
                        url.queryItems = [URLQueryItem(name: "key", value: SpaceliftLoginCrypto.encode(publicPEM)),
                                          URLQueryItem(name: "port", value: String(port.rawValue))]
                        guard let loginURL = url.url else { self.finish(.failure(Self.localError)); return }
                        self.browserTask = Task {
                            let opened = await openBrowser(loginURL)
                            if !opened {
                                self.queue.async { self.finish(.failure(APIError.message("Could not open the browser for Spacelift sign-in."))) }
                            }
                        }
                    case .failed:
                        self.finish(.failure(Self.localError))
                    default: break
                    }
                }
                listener.start(queue: self.queue)
            } catch {
                self.finish(.failure(Self.localError))
            }
        }
    }

    func cancel() {
        queue.async {
            self.cancelled = true
            if self.continuation != nil { self.finish(.failure(CancellationError())) }
        }
    }

    private static var localError: APIError {
        .message("Could not start the secure local Spacelift sign-in callback. Sign in again.")
    }

    private func accept(_ connection: NWConnection) {
        guard !finished, connections.count < 8 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        let deadline = DispatchWorkItem { self.close(connection) }
        deadlines[id] = deadline
        queue.asyncAfter(deadline: .now() + 5, execute: deadline)
        connection.stateUpdateHandler = { state in
            if case .failed = state { self.close(connection) }
        }
        connection.start(queue: queue)
        receive(connection, bytes: Data())
    }

    private func receive(_ connection: NWConnection, bytes: Data) {
        guard !finished, connections[ObjectIdentifier(connection)] != nil else { return }
        let maximum = 32_768
        guard bytes.count < maximum else { respond(connection, status: "431 Request Header Fields Too Large"); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(4096, maximum - bytes.count)) { data, _, complete, error in
            guard !self.finished, self.connections[ObjectIdentifier(connection)] != nil else { return }
            var request = bytes
            if let data { request.append(data) }
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                // This endpoint accepts exactly one bodyless HTTP request per connection.
                guard end.upperBound == request.endIndex else { self.respond(connection, status: "400 Bad Request"); return }
                self.handle(request, connection: connection)
            } else if complete || error != nil {
                self.close(connection)
            } else {
                self.receive(connection, bytes: request)
            }
        }
    }

    private func handle(_ bytes: Data, connection: NWConnection) {
        guard bytes.allSatisfy({ $0 == 9 || $0 == 10 || $0 == 13 || (32...126).contains($0) }),
              let text = String(data: bytes, encoding: .ascii) else {
            respond(connection, status: "400 Bad Request"); return
        }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2] == "HTTP/1.1", request[1].hasPrefix("/"),
              !request[1].hasPrefix("//"),
              let target = URLComponents(string: String(request[1])), target.host == nil,
              target.scheme == nil, target.fragment == nil else {
            respond(connection, status: "400 Bad Request"); return
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst().dropLast(2) {
            guard let colon = line.firstIndex(of: ":") else { respond(connection, status: "400 Bad Request"); return }
            let name = String(line[..<colon]).lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  headers[name] == nil else { respond(connection, status: "400 Bad Request"); return }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["host"] == "localhost:\(port)" || headers["host"] == "127.0.0.1:\(port)",
              headers["transfer-encoding"] == nil,
              headers["content-length"] == nil || headers["content-length"] == "0" else {
            respond(connection, status: "400 Bad Request"); return
        }
        let items = target.queryItems ?? []
        guard request[0] == "GET", target.percentEncodedPath == "/",
              items.contains(where: { $0.name == "token" || $0.name == "key" }) else {
            respond(connection, status: "404 Not Found"); return
        }
        guard validationTask == nil, items.count == 2,
              items.filter({ $0.name == "token" }).count == 1,
              items.filter({ $0.name == "key" }).count == 1,
              let encryptedToken = items.first(where: { $0.name == "token" })?.value,
              let encryptedKey = items.first(where: { $0.name == "key" })?.value,
              let privateKey,
              let token = try? SpaceliftLoginCrypto.decrypt(token: encryptedToken, key: encryptedKey, privateKey: privateKey) else {
            // Spoofed callbacks and probes cannot end another pending login.
            respond(connection, status: "400 Bad Request"); return
        }
        validationTask = Task {
            do {
                let result = try await GraphQL.request(endpoint: endpoint, token: token,
                    query: "query PRMonitorBrowserViewer { viewer { id } }", session: session)
                guard let viewer = result["viewer"] as? [String: Any],
                      let id = viewer["id"] as? String, !id.isEmpty else {
                    throw APIError.message("No authenticated viewer")
                }
                try Task.checkCancellation()
                self.queue.async {
                    guard !self.finished else { return }
                    self.respond(connection, status: "303 See Other", location: "/auth_success") {
                        self.finish(.success(token))
                    }
                }
            } catch {
                self.queue.async {
                    guard !self.finished else { return }
                    // Upstream errors can echo the token. Never expose their text.
                    self.respond(connection, status: "303 See Other", location: "/auth_failure") {
                        self.finish(.failure(APIError.message("Spacelift did not accept this session for the configured account. Check account access and sign in again.")))
                    }
                }
            }
        }
    }

    private func respond(_ connection: NWConnection, status: String, location: String? = nil,
                         completion: (() -> Void)? = nil) {
        guard connections[ObjectIdentifier(connection)] != nil else { completion?(); return }
        var response = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
        if let location {
            var destination = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
            destination.path = location
            response += "Location: \(destination.url!.absoluteString)\r\n"
        }
        response += "\r\n"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            self.close(connection)
            completion?()
        })
    }

    private func close(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        deadlines.removeValue(forKey: id)?.cancel()
        connections.removeValue(forKey: id)
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func finish(_ result: Result<String, Error>) {
        guard !finished else { return }
        finished = true
        timeoutWork?.cancel()
        timeoutWork = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for connection in Array(connections.values) { close(connection) }
        browserTask?.cancel()
        browserTask = nil
        validationTask?.cancel()
        validationTask = nil
        privateKey = nil
        if ownsSession { session.invalidateAndCancel() }
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}

private final class NoLoginRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Official wire format (not AES-GCM):
// https://github.com/spacelift-io/spacectl/blob/main/browserauth/browserauth.go
// https://github.com/spacelift-io/spacectl/blob/main/internal/crypto.go
// viewer { id } authentication check:
// https://github.com/spacelift-io/spacectl/blob/main/client/client.go
internal enum SpaceliftLoginCrypto {
    static func makePrivateKey() throws -> SecKey {
        guard let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                               kSecAttrKeySizeInBits: 4096] as CFDictionary, nil) else {
            throw APIError.message("Could not generate sign-in key.")
        }
        return key
    }

    static func publicPEM(for privateKey: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let exported = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw APIError.message("Could not export sign-in key.")
        }
        let algorithm = Data([0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00])
        let der = asn1(0x30, algorithm + asn1(0x03, Data([0]) + exported))
        let base64 = der.base64EncodedString()
        var pem = "-----BEGIN RSA PUBLIC KEY-----\n"
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex
            pem += base64[index..<end] + "\n"
            index = end
        }
        pem += "-----END RSA PUBLIC KEY-----\n"
        return Data(pem.utf8)
    }

    private static func asn1(_ tag: UInt8, _ content: Data) -> Data {
        var length = content.count
        var bytes: [UInt8] = []
        repeat { bytes.insert(UInt8(length & 255), at: 0); length >>= 8 } while length > 0
        let prefix: [UInt8] = content.count < 128 ? [UInt8(content.count)] : [0x80 | UInt8(bytes.count)] + bytes
        return Data([tag] + prefix) + content
    }

    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }

    static func decrypt(token: String, key: String, privateKey: SecKey) throws -> String {
        guard let encryptedKey = decode(key), encryptedKey.count == 512,
              let encryptedToken = decode(token), encryptedToken.count >= 32,
              encryptedToken.count % kCCBlockSizeAES128 == 0,
              let aesKey = SecKeyCreateDecryptedData(privateKey, .rsaEncryptionOAEPSHA512, encryptedKey as CFData, nil) as Data?,
              [16, 24, 32].contains(aesKey.count) else { throw APIError.message("Invalid sign-in callback.") }
        let iv = encryptedToken.prefix(kCCBlockSizeAES128)
        let ciphertext = encryptedToken.dropFirst(kCCBlockSizeAES128)
        var plaintext = Data(count: ciphertext.count)
        var count = 0
        let capacity = plaintext.count
        let status = plaintext.withUnsafeMutableBytes { output in
            aesKey.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    ciphertext.withUnsafeBytes { input in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, aesKey.count, ivBytes.baseAddress,
                                input.baseAddress, ciphertext.count, output.baseAddress, capacity, &count)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw APIError.message("Invalid sign-in callback.") }
        plaintext.count = count
        guard let token = String(data: plaintext, encoding: .utf8), !token.isEmpty,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw APIError.message("Invalid sign-in callback.") }
        return token
    }
}
