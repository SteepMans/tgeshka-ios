import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// TGeshka: the HTTP layer of TGeshkaH2Session on URLSession. HTTPS goes as HTTP/2 (ALPN h2), as the CDN needs:
// over HTTP/1.1 the edge holds the down stream in 16 KB pieces. Every down stream gets a session (and a
// connection) of its own, so a dead connection is dropped with its stream and never taken for the next one; the
// ups share one session per transport session. All callbacks come on the given queue.
// Builds on Linux too (FoundationNetworking): Tests/TGeshkaH2 runs it against the gateway.

final class TGeshkaH2DispatchScheduler: TGeshkaH2Scheduler {
    private final class Token: TGeshkaH2Cancellable, @unchecked Sendable {
        private var block: (() -> Void)?

        init(_ block: @escaping () -> Void) {
            self.block = block
        }

        func cancel() {
            self.block = nil
        }

        func fire() {
            let block = self.block
            self.block = nil
            block?()
        }
    }

    private let queue: DispatchQueue

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    var now: Double {
        return Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
    }

    func schedule(after delay: Double, _ block: @escaping () -> Void) -> TGeshkaH2Cancellable {
        let token = Token(block)
        self.queue.asyncAfter(deadline: .now() + max(0.0, delay), execute: {
            token.fire()
        })
        return token
    }
}

final class TGeshkaH2URLSessionHttp: NSObject, TGeshkaH2Http, URLSessionDataDelegate, @unchecked Sendable {
    private final class Up {
        let completion: (TGeshkaH2Response?, String?) -> Void
        var body = Data()

        init(completion: @escaping (TGeshkaH2Response?, String?) -> Void) {
            self.completion = completion
        }
    }

    private final class DownDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let stream: Int
        private weak var sink: TGeshkaH2DownSink?

        init(stream: Int, sink: TGeshkaH2DownSink) {
            self.stream = stream
            self.sink = sink
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let status = (dataTask.response as? HTTPURLResponse)?.statusCode ?? 0
            self.sink?.downData(stream: self.stream, status: status, data: data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            self.sink?.downEnded(stream: self.stream, status: status, error: error.map { $0.localizedDescription })
            session.finishTasksAndInvalidate()
        }
    }

    private final class DownHandle: TGeshkaH2Cancellable {
        private var session: URLSession?
        var task: URLSessionDataTask?

        init(session: URLSession) {
            self.session = session
        }

        func cancel() {
            self.task?.cancel()
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
        }
    }

    private let baseUrl: String
    private let delegateQueue: OperationQueue
    private let makeConfiguration: () -> URLSessionConfiguration
    private var upSession: URLSession?
    private var ups: [ObjectIdentifier: Up] = [:]
    private var invalidated = false

    init(baseUrl: String, queue: DispatchQueue, configuration: @escaping () -> URLSessionConfiguration = TGeshkaH2URLSessionHttp.defaultConfiguration) {
        self.baseUrl = baseUrl
        self.makeConfiguration = configuration
        let delegateQueue = OperationQueue()
        delegateQueue.name = "TGeshkaH2"
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        self.delegateQueue = delegateQueue
        super.init()
    }

    static func defaultConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 60.0
        #if os(iOS) || os(macOS)
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        #endif
        return configuration
    }

    private func makeRequest(_ request: TGeshkaH2Request) -> URLRequest? {
        guard var components = URLComponents(string: self.baseUrl) else {
            return nil
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path + request.path
        components.queryItems = request.query.map { URLQueryItem(name: $0.name, value: $0.value) }
        guard let url = components.url else {
            return nil
        }
        var result = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeout)
        result.httpMethod = "GET"
        for header in request.headers {
            result.setValue(header.value, forHTTPHeaderField: header.name)
        }
        return result
    }

    func openDown(_ request: TGeshkaH2Request, stream: Int, sink: TGeshkaH2DownSink) -> TGeshkaH2Cancellable {
        let delegate = DownDelegate(stream: stream, sink: sink)
        let session = URLSession(configuration: self.makeConfiguration(), delegate: delegate, delegateQueue: self.delegateQueue)
        let handle = DownHandle(session: session)
        if !self.invalidated, let urlRequest = self.makeRequest(request) {
            let task = session.dataTask(with: urlRequest)
            handle.task = task
            task.resume()
        }
        return handle
    }

    func sendUp(_ request: TGeshkaH2Request, completion: @escaping (TGeshkaH2Response?, String?) -> Void) {
        if self.invalidated {
            return
        }
        guard let urlRequest = self.makeRequest(request) else {
            return
        }
        let session: URLSession
        if let current = self.upSession {
            session = current
        } else {
            session = URLSession(configuration: self.makeConfiguration(), delegate: self, delegateQueue: self.delegateQueue)
            self.upSession = session
        }
        let task = session.dataTask(with: urlRequest)
        self.ups[ObjectIdentifier(task)] = Up(completion: completion)
        task.resume()
    }

    func resetUp() {
        let session = self.upSession
        self.upSession = nil
        session?.finishTasksAndInvalidate()
    }

    func invalidate() {
        self.invalidated = true
        self.resetUp()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let up = self.ups[ObjectIdentifier(dataTask)] else {
            return
        }
        if up.body.count < 4096 {
            up.body.append(data.prefix(4096 - up.body.count))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let up = self.ups.removeValue(forKey: ObjectIdentifier(task)) else {
            return
        }
        if error == nil, let response = task.response as? HTTPURLResponse {
            let duplicate = response.value(forHTTPHeaderField: TGeshkaH2Wire.dupHeader) == "1"
            up.completion(TGeshkaH2Response(status: response.statusCode, duplicate: duplicate, body: up.body), nil)
        } else {
            up.completion(nil, error?.localizedDescription ?? "no response")
        }
    }
}
