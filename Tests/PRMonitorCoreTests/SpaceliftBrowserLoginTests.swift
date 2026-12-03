import Foundation
import Network
import Security
import CommonCrypto
import Testing
@testable import PRMonitorCore

@Suite struct SpaceliftBrowserLoginTests {
    @Test func officialHandshakeIgnoresProbesAndSpoofedCallbacksThenAuthenticatesViewer() async throws {
        let fixture = BrowserLoginFixture()
        let token = try await fixture.login.signIn { url in
            // Act as an independent browser, not a child network operation that
            // is cancelled when the opener task is cleaned up after success.
            await Task.detached {
            do {
                #expect(url.scheme == "https")
                #expect(url.host == fixture.endpoint.host)
                #expect(url.path == "/cli_login")
                #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.count == 2)
                let valid = try encryptedCallback(loginURL: url, token: fixture.token)
                let base = valid.deletingQuery()
                #expect(try await callbackStatus(base.appendingPathComponent("favicon.ico")) == 404)
                #expect(try await callbackStatus(base) == 404)
                #expect(try await callbackStatus(URL(string: base.absoluteString + "?token=bad&key=bad")!) == 400)
                #expect(try await callbackStatus(URL(string: base.absoluteString + "?token=bad&token=bad&key=bad")!) == 400)
                var wrongKey = URLComponents(url: valid, resolvingAgainstBaseURL: false)!
                wrongKey.queryItems = wrongKey.queryItems!.map {
                    $0.name == "key" ? URLQueryItem(name: "key", value: rawURLBase64(Data(repeating: 0, count: 512))) : $0
                }
                #expect(try await callbackStatus(wrongKey.url!) == 400)
                var invalidPadding = URLComponents(url: valid, resolvingAgainstBaseURL: false)!
                let ciphertextText = try #require(invalidPadding.queryItems?.first(where: { $0.name == "token" })?.value)
                var ciphertext = try unbase64(ciphertextText)
                ciphertext[ciphertext.count - 17] ^= 0xff
                invalidPadding.queryItems = invalidPadding.queryItems!.map {
                    $0.name == "token" ? URLQueryItem(name: "token", value: rawURLBase64(ciphertext)) : $0
                }
                #expect(try await callbackStatus(invalidPadding.url!) == 400)
                #expect(try await callbackStatus(valid) == 303)
                return true
            } catch { Issue.record(error); return false }
            }.value
        }
        #expect(token == fixture.token)
        #expect(fixture.requestCount == 1)
    }

    @Test func correctlyEncryptedTokenStillRequiresAccountAPIAuthorization() async throws {
        let fixture = BrowserLoginFixture(denied: true)
        do {
            _ = try await fixture.login.signIn { url in
                await Task.detached {
                do {
                    #expect(try await callbackStatus(encryptedCallback(loginURL: url, token: fixture.token)) == 303)
                    return true
                } catch { Issue.record(error); return false }
                }.value
            }
            Issue.record("An encrypted token alone is not proof of API authentication")
        } catch {
            #expect(error.localizedDescription.contains("sign in again"))
            #expect(!error.localizedDescription.contains(fixture.token))
        }
        #expect(fixture.requestCount == 1)
    }

    @Test func cancellationClosesPendingListener() async throws {
        let fixture = BrowserLoginFixture()
        let (urls, continuation) = AsyncStream<URL>.makeStream()
        let task = Task {
            try await fixture.login.signIn { url in
                continuation.yield(url)
                continuation.finish()
                return true
            }
        }
        var iterator = urls.makeAsyncIterator()
        let url = try #require(await iterator.next())
        let callback = try encryptedCallback(loginURL: url, token: fixture.token)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancellation must not return a credential")
        } catch { #expect(error is CancellationError) }
        do {
            _ = try await callbackStatus(callback)
            Issue.record("Cancelled listener must be closed")
        } catch { /* Connection refusal is expected. */ }
        #expect(fixture.requestCount == 0)
    }

    @Test func timeoutAndBrowserFailureAreActionable() async throws {
        let fixture = BrowserLoginFixture()
        let quick = SpaceliftBrowserLogin(endpoint: fixture.endpoint, session: fixture.session, timeout: 0.01)
        do {
            _ = try await quick.signIn { _ in true }
            Issue.record("Missing callback must time out")
        } catch { #expect(error.localizedDescription.contains("timed out")) }
        do {
            _ = try await fixture.login.signIn { _ in false }
            Issue.record("Browser failure must end login")
        } catch { #expect(error.localizedDescription.contains("open the browser")) }
        #expect(fixture.requestCount == 0)
    }

    @Test func rejectsUnsafeEndpointWithoutOpeningBrowser() async throws {
        let login = SpaceliftBrowserLogin(endpoint: URL(string: "http://account.example/graphql")!)
        do {
            _ = try await login.signIn { _ in Issue.record("Unsafe endpoint must not open"); return false }
            Issue.record("HTTP must not receive login credentials")
        } catch { #expect(error.localizedDescription.contains("HTTPS account endpoint")) }
    }
}

private func rawURLBase64(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func unbase64(_ text: String) throws -> Data {
    let value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return try #require(Data(base64Encoded: value + String(repeating: "=", count: (4 - value.count % 4) % 4)))
}

/// Independent reader checks that the public key really is PEM/PKIX as Go expects,
/// not a PKCS#1 blob with an incorrect label that an in-process round trip could hide.
private func publicKey(from loginURL: URL) throws -> SecKey {
    let query = try #require(URLComponents(url: loginURL, resolvingAgainstBaseURL: false)?.queryItems)
    let encoded = try #require(query.first(where: { $0.name == "key" })?.value)
    let pem = try #require(String(data: unbase64(encoded), encoding: .utf8))
    #expect(pem.hasPrefix("-----BEGIN RSA PUBLIC KEY-----\n"))
    #expect(pem.hasSuffix("-----END RSA PUBLIC KEY-----\n"))
    let base64 = pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
    let der = try #require(Data(base64Encoded: base64))
    var offset = 0
    func element(_ data: Data, _ expected: UInt8, _ offset: inout Int) throws -> Data {
        let bytes = [UInt8](data)
        #expect(bytes[offset] == expected)
        offset += 1
        var length = Int(bytes[offset]); offset += 1
        if length & 128 != 0 {
            let count = length & 127
            length = 0
            for _ in 0..<count { length = (length << 8) | Int(bytes[offset]); offset += 1 }
        }
        let result = data.subdata(in: offset..<(offset + length))
        offset += length
        return result
    }
    let sequence = try element(der, 0x30, &offset)
    #expect(offset == der.count)
    offset = 0
    let algorithm = try element(sequence, 0x30, &offset)
    #expect(algorithm == Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00]))
    let bits = try element(sequence, 0x03, &offset)
    #expect(bits.first == 0)
    let key = try #require(SecKeyCreateWithData(Data(bits.dropFirst()) as CFData,
        [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil))
    #expect(SecKeyGetBlockSize(key) == 512)
    return key
}

private func encryptedCallback(loginURL: URL, token: String) throws -> URL {
    let key = try publicKey(from: loginURL)
    let aesKey = Data(repeating: 0x2a, count: 32)
    let iv = Data(repeating: 0x17, count: 16)
    let input = Data(token.utf8)
    var output = Data(count: input.count + kCCBlockSizeAES128)
    let capacity = output.count
    var written = 0
    let status = output.withUnsafeMutableBytes { destination in
        aesKey.withUnsafeBytes { key in
            iv.withUnsafeBytes { iv in
                input.withUnsafeBytes { source in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            key.baseAddress, aesKey.count, iv.baseAddress, source.baseAddress, input.count,
                            destination.baseAddress, capacity, &written)
                }
            }
        }
    }
    #expect(status == kCCSuccess)
    output.count = written
    let encryptedKey = try #require(SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA512, aesKey as CFData, nil) as Data?)
    let port = try #require(URLComponents(url: loginURL, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "port" })?.value)
    var callback = URLComponents(string: "http://127.0.0.1:\(port)/")!
    callback.queryItems = [URLQueryItem(name: "token", value: rawURLBase64(iv + output)),
                           URLQueryItem(name: "key", value: rawURLBase64(encryptedKey))]
    return try #require(callback.url)
}

private extension URL {
    func deletingQuery() -> URL {
        var parts = URLComponents(url: self, resolvingAgainstBaseURL: false)!
        parts.queryItems = nil
        return parts.url!
    }
}

private final class CallbackNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

private func callbackStatus(_ url: URL) async throws -> Int {
    let session = URLSession(configuration: .ephemeral, delegate: CallbackNoRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url)
    request.timeoutInterval = 2
    let (_, response) = try await session.data(for: request)
    let http = try #require(response as? HTTPURLResponse)
    if http.statusCode == 303 {
        #expect(http.value(forHTTPHeaderField: "Location")?.hasPrefix("https://") == true)
        #expect(http.value(forHTTPHeaderField: "Location")?.contains("token=") == false)
    }
    return http.statusCode
}

private final class BrowserLoginFixture: @unchecked Sendable {
    let endpoint: URL
    let session: URLSession
    let token = "synthetic-browser-session-not-a-real-secret"
    var login: SpaceliftBrowserLogin { SpaceliftBrowserLogin(endpoint: endpoint, session: session, timeout: 10) }
    private let lock = NSLock()
    private var count = 0
    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return count }

    init(denied: Bool = false) {
        endpoint = URL(string: "https://\(UUID().uuidString.lowercased()).app.spacelift.io/graphql")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BrowserViewerProtocol.self]
        session = URLSession(configuration: configuration)
        BrowserViewerProtocol.register(endpoint.host!) { [weak self] request in
            guard let self else { throw APIError.message("Missing fixture") }
            self.lock.lock(); self.count += 1; self.lock.unlock()
            #expect(request.url == self.endpoint)
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(self.token)")
            return denied ? ["errors": [["message": "unauthorized \(self.token)"]]] : ["data": ["viewer": ["id": "human@example.invalid"]]]
        }
    }

    deinit {
        BrowserViewerProtocol.unregister(endpoint.host!)
        session.invalidateAndCancel()
    }
}

private final class BrowserViewerProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handlers: [String: (URLRequest) throws -> [String: Any]] = [:]
    static func register(_ host: String, _ handler: @escaping (URLRequest) throws -> [String: Any]) {
        lock.lock(); defer { lock.unlock() }; handlers[host] = handler
    }
    static func unregister(_ host: String) { lock.lock(); defer { lock.unlock() }; handlers.removeValue(forKey: host) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handlers[request.url!.host!]; Self.lock.unlock()
        do {
            let handler = try #require(handler)
            let body = try JSONSerialization.data(withJSONObject: handler(request))
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
