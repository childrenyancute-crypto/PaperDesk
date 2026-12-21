import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Errors raised while fetching a reference PDF.
enum ReferencePDFDownloadError: LocalizedError {
    case invalidURL
    case credentialsNotAllowed
    case localOrPrivateEndpoint
    case dnsResolutionFailed
    case tooManyRedirects
    case invalidRedirect
    case invalidResponse
    case httpStatus(Int)
    case responseTooLarge
    case downloadTooLarge
    case notPDF
    case timedOut
    case cancelled
    case fileCreationFailed
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return L("请提供有效的 HTTPS PDF 地址。", "The reference URL is not a valid HTTPS URL.")
        case .credentialsNotAllowed:
            return L("请使用无需账户凭据的公开下载链接。", "Reference URLs with embedded credentials are not allowed.")
        case .localOrPrivateEndpoint:
            return L("请使用可公开访问的 PDF 地址。", "The reference URL points to a local or private network endpoint.")
        case .dnsResolutionFailed:
            return L("无法找到该下载网站的公网地址。", "The reference host could not be resolved to a public address.")
        case .tooManyRedirects:
            return L("下载地址跳转过多，请换一个 PDF 直链。", "The reference URL redirected too many times.")
        case .invalidRedirect:
            return L("下载链接跳转到了无法使用的地址。", "The reference URL redirected to an unsafe destination.")
        case .invalidResponse:
            return L("下载网站没有返回有效的响应。", "The reference server returned an invalid response.")
        case .httpStatus(let status):
            return L("下载网站返回了 HTTP \(status)。", "The reference server returned HTTP status \(status).")
        case .responseTooLarge, .downloadTooLarge:
            return L("PDF 超过了自动下载的大小限制。", "The reference PDF is larger than the allowed download limit.")
        case .notPDF:
            return L("链接返回的内容不是 PDF，请提供直链。", "The reference response is not a PDF.")
        case .timedOut:
            return L("PDF 下载超时。", "The reference download timed out.")
        case .cancelled:
            return L("PDF 下载已取消。", "The reference download was cancelled.")
        case .fileCreationFailed:
            return L("无法创建用于下载 PDF 的临时文件。", "A temporary file for the reference PDF could not be created.")
        case .writeFailed:
            return L("无法写入下载的临时 PDF。", "The reference PDF could not be written to a temporary file.")
        }
    }
}

/// Downloads a public HTTPS PDF into a caller-owned temporary file.
///
/// The returned file is intentionally not moved into the library. Callers own
/// its lifetime and should remove it after PDFKit has finished inspecting it.
enum ReferencePDFDownload {
    private static let maximumBytes: Int64 = 80 * 1024 * 1024
    private static let timeoutNanoseconds: UInt64 = 38 * 1_000_000_000
    private static let maximumRedirects = 8
    private static let pdfHeader = Data("%PDF-".utf8)
    private static let acceptedMediaType = "application/pdf, application/octet-stream;q=0.9, */*;q=0.1"

    /// Fetches `url` without blocking the caller's actor, returning a unique
    /// temporary file URL on success. The caller must delete the returned file.
    static func download(_ url: URL) async throws -> URL {
        // DNS APIs are synchronous. Keep the preflight and the URLSession
        // delegate off the main actor even when the caller is a SwiftUI view.
        let worker = Task.detached(priority: .userInitiated) {
            try await performDownload(from: url)
        }
        return try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: {
            worker.cancel()
        })
    }

    private static func performDownload(from url: URL) async throws -> URL {
        try Task.checkCancellation()
        try validateEndpoint(url)
        try Task.checkCancellation()

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperdesk-reference-\(UUID().uuidString).pdf", isDirectory: false)

        let operation: DownloadOperation
        do {
            operation = try DownloadOperation(outputURL: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }

        do {
            return try await operation.run(initialURL: url)
        } catch {
            // DownloadOperation also removes partial files. Keeping this
            // cleanup here covers failures that happen before it starts.
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    private static func validateEndpoint(_ url: URL) throws {
        guard url.isFileURL == false,
              let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host, !host.isEmpty,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ReferencePDFDownloadError.invalidURL
        }

        if components.user != nil || components.password != nil {
            throw ReferencePDFDownloadError.credentialsNotAllowed
        }

        let normalizedHost = host
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        guard !normalizedHost.isEmpty,
              !normalizedHost.contains("%"),
              !normalizedHost.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw ReferencePDFDownloadError.invalidURL
        }

        // These names are local-only namespaces even when a resolver happens
        // to return an address for them.
        let localSuffixes = [".localhost", ".local", ".internal", ".lan", ".home", ".test", ".invalid"]
        if normalizedHost == "localhost" || localSuffixes.contains(where: { normalizedHost.hasSuffix($0) }) {
            throw ReferencePDFDownloadError.localOrPrivateEndpoint
        }

        if let isPublic = isPublicNumericAddress(normalizedHost) {
            guard isPublic else { throw ReferencePDFDownloadError.localOrPrivateEndpoint }
            return
        }

        let addresses = try resolve(host: normalizedHost)
        guard !addresses.isEmpty,
              addresses.allSatisfy({ isPublicNumericAddress($0) == true }) else {
            throw ReferencePDFDownloadError.localOrPrivateEndpoint
        }
    }

    /// Resolves every address currently returned by the system resolver. A
    /// host is accepted only when all returned addresses are public. This is a
    /// preflight guard: URLSession performs its own DNS lookup later, so it
    /// cannot completely eliminate a DNS-rebinding race without taking over
    /// the socket; redirects and the final response are checked again.
    private static func resolve(host: String) throws -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        let status = host.withCString { hostname in
            getaddrinfo(hostname, nil, &hints, &result)
        }
        guard status == 0, let first = result else {
            throw ReferencePDFDownloadError.dnsResolutionFailed
        }
        defer { freeaddrinfo(first) }

        var addresses: [String] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            let address = info.pointee.ai_addr
            if let address {
                var numericHost = [CChar](repeating: 0, count: 128)
                let status = getnameinfo(
                    address,
                    info.pointee.ai_addrlen,
                    &numericHost,
                    socklen_t(numericHost.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if status == 0 {
                    addresses.append(String(cString: numericHost))
                }
            }
            current = info.pointee.ai_next
        }
        guard !addresses.isEmpty else { throw ReferencePDFDownloadError.dnsResolutionFailed }
        return addresses
    }

    /// Returns nil for a hostname and a Boolean for a numeric IPv4/IPv6 host.
    private static func isPublicNumericAddress(_ value: String) -> Bool? {
        var ipv4 = in_addr()
        let ipv4Result = value.withCString { inet_pton(AF_INET, $0, &ipv4) }
        if ipv4Result == 1 {
            let networkOrder = UInt32(bigEndian: ipv4.s_addr)
            let bytes = [
                UInt8((networkOrder >> 24) & 0xff),
                UInt8((networkOrder >> 16) & 0xff),
                UInt8((networkOrder >> 8) & 0xff),
                UInt8(networkOrder & 0xff)
            ]
            return isPublicIPv4(bytes)
        }

        var ipv6 = in6_addr()
        let ipv6Result = value.withCString { inet_pton(AF_INET6, $0, &ipv6) }
        guard ipv6Result == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        guard bytes.count == 16 else { return false }

        // IPv4-mapped IPv6 addresses must receive the IPv4 rules too.
        if bytes.prefix(10).allSatisfy({ $0 == 0 }),
           bytes[10] == 0xff, bytes[11] == 0xff {
            return isPublicIPv4(Array(bytes[12..<16]))
        }
        // IPv4-compatible IPv6 is deprecated, but some resolvers still
        // return it. Apply the IPv4 rules instead of treating it as public.
        if bytes.prefix(12).allSatisfy({ $0 == 0 }) {
            return isPublicIPv4(Array(bytes[12..<16]))
        }

        let isAllZero = bytes.allSatisfy({ $0 == 0 })
        let isLoopback = bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] == 1
        let isUniqueLocal = (bytes[0] & 0xfe) == 0xfc
        let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
        let isMulticast = bytes[0] == 0xff
        let isDocumentation = bytes[0] == 0x20 && bytes[1] == 0x01
            && bytes[2] == 0x0d && bytes[3] == 0xb8
        let isDeprecatedSiteLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0xc0

        // Treat unspecified, loopback, link-local, ULA, multicast, site-local
        // and documentation ranges as non-public. Other globally routed IPv6
        // addresses are allowed.
        return !(isAllZero || isLoopback || isUniqueLocal || isLinkLocal || isMulticast
            || isDocumentation || isDeprecatedSiteLocal)
    }

    private static func isPublicIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        let first = bytes[0]
        let second = bytes[1]
        let third = bytes[2]

        if first == 0 || first == 10 || first == 127 || first >= 224 {
            return false
        }
        if first == 100 && (64...127).contains(second) { return false } // RFC 6598
        if first == 169 && second == 254 { return false } // link-local
        if first == 172 && (16...31).contains(second) { return false }
        if first == 192 && (second == 0 || second == 168) { return false }
        if first == 198 && (second == 18 || second == 19 || (second == 51 && third == 100)) { return false }
        if first == 203 && second == 0 && third == 113 { return false }
        return !(first == 255 && second == 255 && third == 255 && bytes[3] == 255)
    }

    private final class DownloadOperation: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let outputURL: URL
        private let stateLock = NSLock()
        private var continuation: CheckedContinuation<URL, Error>?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var timeoutTask: Task<Void, Never>?
        private var fileHandle: FileHandle?
        private var finished = false
        private var byteCount: Int64 = 0
        private var header = Data()
        private var redirectCount = 0

        init(outputURL: URL) throws {
            self.outputURL = outputURL
            let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            guard FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: attributes) else {
                throw ReferencePDFDownloadError.fileCreationFailed
            }
            do {
                self.fileHandle = try FileHandle(forWritingTo: outputURL)
            } catch {
                try? FileManager.default.removeItem(at: outputURL)
                throw ReferencePDFDownloadError.fileCreationFailed
            }
            super.init()
        }

        func run(initialURL: URL) async throws -> URL {
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    begin(initialURL: initialURL, continuation: continuation)
                }
            }, onCancel: { [weak self] in
                self?.cancel()
            })
        }

        private func begin(initialURL: URL, continuation: CheckedContinuation<URL, Error>) {
            stateLock.lock()
            if finished {
                stateLock.unlock()
                continuation.resume(throwing: ReferencePDFDownloadError.cancelled)
                return
            }
            self.continuation = continuation
            stateLock.unlock()

            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = TimeInterval(ReferencePDFDownload.timeoutNanoseconds) / 1_000_000_000
            configuration.timeoutIntervalForResource = TimeInterval(ReferencePDFDownload.timeoutNanoseconds) / 1_000_000_000
            configuration.httpCookieStorage = nil
            configuration.httpCookieAcceptPolicy = .never
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

            let delegateQueue = OperationQueue()
            delegateQueue.maxConcurrentOperationCount = 1
            delegateQueue.qualityOfService = .utility
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)

            var request = URLRequest(url: initialURL)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = configuration.timeoutIntervalForRequest
            request.httpShouldHandleCookies = false
            request.setValue(ReferencePDFDownload.acceptedMediaType, forHTTPHeaderField: "Accept")
            request.setValue("PaperDesk/1.0", forHTTPHeaderField: "User-Agent")
            let task = session.dataTask(with: request)
            let watchdog = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: ReferencePDFDownload.timeoutNanoseconds)
                } catch {
                    return
                }
                self?.finish(.failure(ReferencePDFDownloadError.timedOut))
            }

            stateLock.lock()
            if finished {
                stateLock.unlock()
                watchdog.cancel()
                session.invalidateAndCancel()
                return
            }
            self.session = session
            self.task = task
            self.timeoutTask = watchdog
            stateLock.unlock()
            task.resume()
        }

        private func cancel() {
            finish(.failure(ReferencePDFDownloadError.cancelled))
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            do {
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw ReferencePDFDownloadError.invalidResponse
                }
                guard (200...299).contains(httpResponse.statusCode) else {
                    throw ReferencePDFDownloadError.httpStatus(httpResponse.statusCode)
                }
                guard let responseURL = response.url ?? dataTask.currentRequest?.url else {
                    throw ReferencePDFDownloadError.invalidResponse
                }
                try ReferencePDFDownload.validateEndpoint(responseURL)
                if response.expectedContentLength > ReferencePDFDownload.maximumBytes {
                    throw ReferencePDFDownloadError.responseTooLarge
                }
                completionHandler(.allow)
            } catch {
                completionHandler(.cancel)
                finish(.failure(error))
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive data: Data
        ) {
            guard !data.isEmpty else { return }

            var failure: Error?
            stateLock.lock()
            if finished {
                stateLock.unlock()
                return
            }

            if Int64(data.count) > ReferencePDFDownload.maximumBytes - byteCount {
                failure = ReferencePDFDownloadError.downloadTooLarge
            } else {
                byteCount += Int64(data.count)
                if header.count < ReferencePDFDownload.pdfHeader.count {
                    let remaining = ReferencePDFDownload.pdfHeader.count - header.count
                    header.append(contentsOf: data.prefix(remaining))
                }
                if header.count == ReferencePDFDownload.pdfHeader.count,
                   header != ReferencePDFDownload.pdfHeader {
                    failure = ReferencePDFDownloadError.notPDF
                } else if let fileHandle {
                    do {
                        try fileHandle.write(contentsOf: data)
                    } catch {
                        failure = ReferencePDFDownloadError.writeFailed
                    }
                } else {
                    failure = ReferencePDFDownloadError.writeFailed
                }
            }
            stateLock.unlock()

            if let failure {
                finish(.failure(failure))
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            stateLock.lock()
            if finished {
                stateLock.unlock()
                completionHandler(nil)
                return
            }
            if redirectCount >= ReferencePDFDownload.maximumRedirects {
                stateLock.unlock()
                completionHandler(nil)
                finish(.failure(ReferencePDFDownloadError.tooManyRedirects))
                return
            }
            redirectCount += 1
            stateLock.unlock()

            guard let destination = request.url else {
                completionHandler(nil)
                finish(.failure(ReferencePDFDownloadError.invalidRedirect))
                return
            }

            do {
                try ReferencePDFDownload.validateEndpoint(destination)
            } catch {
                completionHandler(nil)
                finish(.failure(error))
                return
            }

            // Build a fresh GET request so a redirect cannot carry credentials,
            // cookies, or an authorization header from the previous request.
            var safeRequest = URLRequest(url: destination)
            safeRequest.httpMethod = "GET"
            safeRequest.cachePolicy = .reloadIgnoringLocalCacheData
            safeRequest.timeoutInterval = TimeInterval(ReferencePDFDownload.timeoutNanoseconds) / 1_000_000_000
            safeRequest.httpShouldHandleCookies = false
            safeRequest.setValue(ReferencePDFDownload.acceptedMediaType, forHTTPHeaderField: "Accept")
            safeRequest.setValue("PaperDesk/1.0", forHTTPHeaderField: "User-Agent")
            completionHandler(safeRequest)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                // Never answer HTTP auth, client-certificate, or proxy-auth
                // challenges from stored credentials.
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(error))
                return
            }

            stateLock.lock()
            let validHeader = header == ReferencePDFDownload.pdfHeader
            let hasBytes = byteCount > 0
            stateLock.unlock()
            guard validHeader, hasBytes else {
                finish(.failure(ReferencePDFDownloadError.notPDF))
                return
            }
            finish(.success(outputURL))
        }

        private func finish(_ result: Result<URL, Error>) {
            var continuation: CheckedContinuation<URL, Error>?
            var task: URLSessionDataTask?
            var session: URLSession?
            var timeoutTask: Task<Void, Never>?
            var fileHandle: FileHandle?

            stateLock.lock()
            guard !finished else {
                stateLock.unlock()
                return
            }
            finished = true
            continuation = self.continuation
            self.continuation = nil
            task = self.task
            self.task = nil
            session = self.session
            self.session = nil
            timeoutTask = self.timeoutTask
            self.timeoutTask = nil
            fileHandle = self.fileHandle
            self.fileHandle = nil
            stateLock.unlock()

            timeoutTask?.cancel()
            task?.cancel()
            session?.invalidateAndCancel()
            try? fileHandle?.close()

            switch result {
            case .success(let url):
                continuation?.resume(returning: url)
            case .failure(let error):
                try? FileManager.default.removeItem(at: outputURL)
                continuation?.resume(throwing: error)
            }
        }
    }
}
