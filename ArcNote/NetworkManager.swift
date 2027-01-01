import Foundation
import Alamofire
import Combine
import CoreFlow
import UIKit
import os

private final class LockedChatEventParser: Sendable {
    private let parser = OSAllocatedUnfairLock(initialState: ChatServerSentEventParser())

    func append(_ data: Data) -> [ChatConversationEvent] {
        parser.withLock { $0.append(data) }
    }
}

private struct MergeRawJSONBodyEncoding: ParameterEncoding {
    let body: Data

    func encode(
        _ urlRequest: URLRequestConvertible,
        with parameters: Parameters?
    ) throws -> URLRequest {
        var request = try urlRequest.asURLRequest()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}

private final class DetailRequestLifetime: Sendable {
    private struct State: Sendable {
        var request: DataRequest?
        var ended = false
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func install(_ request: DataRequest) {
        let shouldCancel = state.withLock { state in
            if !state.ended { state.request = request }
            return state.cancelled
        }
        if shouldCancel { request.cancel() }
    }

    @discardableResult
    func cancel() -> Bool {
        let result = state.withLock { state -> (cancelled: Bool, request: DataRequest?) in
            guard !state.ended else { return (false, nil) }
            state.ended = true
            state.cancelled = true
            let request = state.request
            state.request = nil
            return (true, request)
        }
        result.request?.cancel()
        return result.cancelled
    }

    func finish() -> Bool {
        state.withLock { state in
            guard !state.ended else { return false }
            state.ended = true
            state.request = nil
            return true
        }
    }
}

/// The manager owns a single GET. A subscriber owns only its own observation.
/// Completed values leave this table before delivery, including reentrant reads.
@MainActor
private final class SupplementaryReads<Value: Sendable> {
    // All publishers for the same ID share one ticket until invalidation. They
    // keep both the ticket and its key alive, not the manager's lookup table.
    @MainActor
    final class Ticket {
        let key: NSString
        var valid = true

        init(_ id: String) { key = id as NSString }
    }

    private let tickets = NSMapTable<NSString, Ticket>.weakToWeakObjects()

    func ticket(for id: String) -> Ticket {
        if let current = tickets.object(forKey: id as NSString) { return current }
        let ticket = Ticket(id)
        tickets.setObject(ticket, forKey: ticket.key)
        return ticket
    }

    func invalidate(_ id: String) -> Pending? {
        let key = id as NSString
        tickets.object(forKey: key)?.valid = false
        tickets.removeObject(forKey: key)
        return pending.removeValue(forKey: id)
    }

    @MainActor
    final class Pending {
        let lifetime = DetailRequestLifetime()
        let result = CurrentValueSubject<Value?, NetworkError>(nil)
        private let isCurrent: () -> Bool

        init(isCurrent: @escaping () -> Bool) { self.isCurrent = isCurrent }

        var publisher: AnyPublisher<Value, NetworkError> {
            // A previous subscriber can synchronously revoke this ID or session.
            // Filtering after first() still completes every retired waiter.
            result.compactMap { $0 }.first().filter { [isCurrent] _ in isCurrent() }.eraseToAnyPublisher()
        }

        func cancel(_ error: NetworkError = .networkError(CancellationError())) {
            lifetime.cancel()
            result.send(completion: .failure(error))
        }
    }

    var pending: [String: Pending] = [:]
}

// MARK: 网络管理器
@MainActor
final class NetworkManager: ObservableObject, Sendable {
    static let shared = NetworkManager()

    // MARK: 配置
    private static let defaultLinkWriteJournal = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.map {
        NoteLinkWriteJournal(directory: $0.appendingPathComponent("NoteLinkRequests", isDirectory: true))
    }
    private let linkWriteJournal: NoteLinkWriteJournal?
    private let baseURL: String
    private let session: Session
    private let responseDecodeQueue = DispatchQueue(label: "app.chorai.response-decode", qos: .userInitiated)
    private let errorPresenter: ((String) -> Void)?
    private var authToken: String?
    private let linkReads = SupplementaryReads<CardLinksResponse>()
    private let followReads = SupplementaryReads<UserProfileResponse>()
    private var readSession = UUID()
    private let reachabilityManager = NetworkReachabilityManager()

    // MARK: 发布者
    @Published var isConnected: Bool = true
    @Published var isLoading: Bool = false

    // MARK: 订阅管理
    private var cancellables = Set<AnyCancellable>()

    // MARK: 初始化
    private convenience init() {

        // 配置Alamofire Session
        let configuration = URLSessionConfiguration.default
        #if DEBUG
        if LocalDevelopmentPreview.isEnabled {
            configuration.protocolClasses = [LocalPreviewURLProtocol.self]
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
        }
        #endif
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60

        configuration.httpAdditionalHeaders = [
            "Content-Type": "application/json",
            "Accept": "application/json"
        ]
        let serverTrustPolicy = ServerTrustManager(allHostsMustBeEvaluated: false, evaluators: [:])
        self.init(baseURL: APIConfiguration.baseURL, session: Session(configuration: configuration, serverTrustManager: serverTrustPolicy), startsMonitoring: true)
    }

    init(baseURL: String, session: Session, startsMonitoring: Bool = false, errorPresenter: ((String) -> Void)? = nil, linkWriteJournal: NoteLinkWriteJournal? = nil) {
        self.linkWriteJournal = linkWriteJournal ?? Self.defaultLinkWriteJournal
        self.baseURL = baseURL
        self.session = session
        self.errorPresenter = errorPresenter
        let center = NotificationCenter.default
        center.publisher(for: .cardReadSessionDidChange).sink { [weak self] _ in
            self?.resetSupplementaryReads()
        }.store(in: &cancellables)
        center.publisher(for: .cardReadInvalidated).sink { [weak self] event in
            guard let self, let id = event.object as? String,
                  let read = linkReads.invalidate(id) else { return }
            read.cancel()
            finishCancelledRead()
        }.store(in: &cancellables)
        if startsMonitoring { startNetworkMonitoring() }
    }

    // MARK: 认证相关
    func setAuthToken(_ token: String) {
        guard authToken != token else { return }
        self.authToken = token
        resetSupplementaryReads()
    }

    func clearAuthToken() {
        self.authToken = nil
        resetSupplementaryReads()
    }

    private func resetSupplementaryReads() {
        readSession = UUID()
        let links = linkReads.pending.values
        let follows = followReads.pending.values
        linkReads.pending.removeAll()
        followReads.pending.removeAll()
        links.forEach { $0.cancel() }
        follows.forEach { $0.cancel() }
        if !links.isEmpty || !follows.isEmpty { finishCancelledRead() }
    }

    private func finishCancelledRead() {
        if linkReads.pending.isEmpty && followReads.pending.isEmpty { isLoading = false }
    }

    private func sharedRead<Value: Codable & Sendable>(
        _ reads: SupplementaryReads<Value>, id: String, endpoint: String,
        parameters: Parameters? = nil
    ) -> AnyPublisher<Value, NetworkError> {
        if let existing = reads.pending[id] { return existing.publisher }
        let session = readSession
        let ticket = reads.ticket(for: id)
        let read = SupplementaryReads<Value>.Pending { [weak self] in
            ticket.valid && self?.readSession == session
        }
        reads.pending[id] = read
        let request = startRequest(
            endpoint: endpoint, method: .get, parameters: parameters, encoding: URLEncoding.default,
            responseType: Value.self, presentsError: true, acceptResult: { read.lifetime.finish() }
        ) { result in
            guard reads.pending[id] === read else { return }
            reads.pending[id] = nil
            switch result {
            case .success(let value): read.result.send(value)
            case .failure(let error):
                if error.invalidatesCardRead { _ = reads.invalidate(id) }
                read.result.send(completion: .failure(error))
            }
        }
        read.lifetime.install(request)
        return read.publisher
    }

    /// Capture once when a user-scoped feature is created. A retired feature
    /// cannot dispatch with a replacement account's credentials or adopt its response.
    func captureSessionCheck() -> @MainActor @Sendable () -> Bool {
        let token = authToken
        let generation = AuthManager.shared.sessionGeneration
        return { [weak self] in
            guard let self, let token, !token.isEmpty else { return false }
            return self.authToken == token && AuthManager.shared.sessionGeneration == generation
        }
    }

    /// Capture the verified bearer for this registration. A late cleanup may
    /// use the old bearer, but cannot issue a registration for the next login.
    func deviceAlertClient() -> (any DeviceAlertServing)? {
        guard let token = authToken, !token.isEmpty else { return nil }
        return AlertClient(baseURL: baseURL, session: session, token: token, isCurrent: captureSessionCheck())
    }

    private struct AlertClient: DeviceAlertServing {
        let baseURL: String
        let session: Session
        let token: String
        let isCurrent: @MainActor @Sendable () -> Bool

        func register(deviceToken: String) async throws -> String {
            guard isCurrent() else { throw NetworkError.unauthorized }
            var request = try makeRequest(path: APIEnvironment.deviceRegistrationPath, method: "POST")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["platform": "IOS", "device_token": deviceToken])
            let response = await session.request(request).redirect(using: Redirector(behavior: .doNotFollow))
                .serializingData().response
            struct Receipt: Decodable {
                let tokenID: String
                enum CodingKeys: String, CodingKey { case tokenID = "token_id" }
            }
            guard response.response?.statusCode == 201,
                  let data = response.value,
                  let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                  APIEnvironment.deviceRemovalPath(receipt.tokenID) != nil else {
                throw NetworkError.decodingError
            }
            return receipt.tokenID
        }

        func remove(id: String) async throws {
            guard let path = APIEnvironment.deviceRemovalPath(id) else { throw NetworkError.invalidURL }
            let request = try makeRequest(path: path, method: "DELETE")
            let response = await session.request(request).redirect(using: Redirector(behavior: .doNotFollow))
                .serializingData().response
            if response.response?.statusCode == 404 { return }
            guard response.response?.statusCode == 200,
                  let data = response.value,
                  (try? JSONDecoder().decode([String: Bool].self, from: data))?["deleted"] == true else {
                throw NetworkError.decodingError
            }
        }

        private func makeRequest(path: String, method: String) throws -> URLRequest {
            guard let url = URL(string: baseURL + path) else { throw NetworkError.invalidURL }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.httpMethod = method
            request.httpShouldHandleCookies = false
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            return request
        }
    }

    private func authorizedHeaders(extra customHeaders: HTTPHeaders? = nil) -> HTTPHeaders {
        var requestHeaders: HTTPHeaders = [
            "Content-Type": "application/json",
            "Accept": "application/json"
        ]

        if let token = self.authToken, !token.isEmpty {
            requestHeaders.add(.authorization(bearerToken: token))
            print("认证Token: <redacted>")
        }

        if let customHeaders = customHeaders {
            for header in customHeaders {
                requestHeaders.update(header)
            }
            // Header values may contain credentials; never log them.
        }

        return requestHeaders
    }

    private func encodedParameters<T: Encodable>(_ value: T) throws -> Parameters {
        let data = try JSONEncoder().encode(value)
        guard let object = try JSONSerialization.jsonObject(with: data) as? Parameters else {
            throw NetworkError.encodingError
        }
        return object
    }

    nonisolated private static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated { body() } }
        else { DispatchQueue.main.async(execute: body) }
    }

    // Combine's promise stays on its creating actor. Only immutable results and
    // this explicitly isolated callback cross the response queue boundary.
    private static func responseCompletion<Value: Sendable>(
        _ completion: @escaping @MainActor @Sendable (Result<Value, NetworkError>) -> Void
    ) -> @Sendable (Result<Value, NetworkError>) -> Void {
        { result in DispatchQueue.main.async { completion(result) } }
    }

    // Subscribe and cancel on the publisher's owning actor. Combine's legacy
    // AsyncPublisher iterator is non-Sendable and its next() leaves that actor.
    // The stream transfers only Sendable values and keeps immediate results buffered.
    static func firstValue<Value: Sendable, Failure: Error>(
        _ publisher: AnyPublisher<Value, Failure>
    ) async throws -> Value? {
        let pair = AsyncThrowingStream<Value, Error>.makeStream()
        let subscription = publisher.first().sink(receiveCompletion: { @Sendable result in
            switch result {
            case .finished: pair.continuation.finish()
            case .failure(let error): pair.continuation.finish(throwing: error)
            }
        }, receiveValue: { @Sendable value in
            pair.continuation.yield(value)
            pair.continuation.finish()
        })
        defer { subscription.cancel() }
        var iterator = pair.stream.makeAsyncIterator()
        return try await iterator.next()
    }

    // MARK: 通用请求方法
    func request<T: Codable & Sendable>(
        endpoint: String,
        method: HTTPMethod = .get,
        parameters: Parameters? = nil,
        encoding: ParameterEncoding = JSONEncoding.default,
        headers: HTTPHeaders? = nil,
        responseType: T.Type,
        presentsError: Bool = true,
        suppressesPayloadLogging: Bool = false,
        isCredentialExchange: Bool = false,
        onSuccess: (@MainActor @Sendable (T) -> Void)? = nil,
        admission: (@MainActor @Sendable () -> Bool)? = nil
    ) -> AnyPublisher<T, NetworkError> {
        // Preserve the existing eager, shared Future semantics for mutations.
        Future<T, NetworkError> { [weak self] promise in
            Self.onMain {
                guard let self else { promise(.failure(.unknown)); return }
                guard admission?() != false else { promise(.failure(.unauthorized)); return }
                self.startRequest(
                    endpoint: endpoint, method: method, parameters: parameters,
                    encoding: encoding, headers: headers, responseType: responseType,
                    presentsError: presentsError, isCredentialExchange: isCredentialExchange,
                    completion: { result in
                        guard admission?() != false else { promise(.failure(.unauthorized)); return }
                        if let onSuccess, case .success(let value) = result {
                            onSuccess(value)
                            guard admission?() != false else { promise(.failure(.unauthorized)); return }
                        }
                        promise(result)
                    }
                )
            }
        }.eraseToAnyPublisher()
    }

    /// Request creation and delivery own all mutable UI/authentication access.
    @discardableResult
    private func startRequest<T: Codable & Sendable>(
        endpoint: String, method: HTTPMethod, parameters: Parameters? = nil,
        encoding: ParameterEncoding, headers: HTTPHeaders? = nil,
        responseType: T.Type, presentsError: Bool,
        isCredentialExchange: Bool = false,
        acceptResult: @escaping @MainActor @Sendable () -> Bool = { true },
        completion: @escaping @MainActor @Sendable (Result<T, NetworkError>) -> Void
    ) -> DataRequest {
        dispatchPrecondition(condition: .onQueue(.main))
        isLoading = true
        let request = session.request(
            "\(baseURL)\(endpoint)", method: method, parameters: parameters,
            encoding: encoding, headers: isCredentialExchange ? headers : authorizedHeaders(extra: headers),
            requestModifier: { request in
                guard isCredentialExchange else { return }
                request.httpShouldHandleCookies = false
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
            }
        )
        if isCredentialExchange {
            request.redirect(using: Redirector(behavior: .doNotFollow)).cacheResponse(using: ResponseCacher.doNotCache)
        }
        return request.validate().responseData(queue: responseDecodeQueue) { response in
            let prepared = self.prepareResponse(response, as: responseType, isCredentialExchange: isCredentialExchange)
            DispatchQueue.main.async {
                guard acceptResult() else { return }
                self.isLoading = false
                let staleUnauthorized = response.response?.statusCode == 401 && self.authToken == nil
                if presentsError, !staleUnauthorized, let message = prepared.alert, !message.isEmpty {
                    self.presentErrorAlert(message: message)
                }
                completion(prepared.result)
            }
        }
    }

    /// Pure response interpretation; no authentication reads or UI effects.
    nonisolated private func prepareResponse<T: Codable & Sendable>(
        _ response: AFDataResponse<Data>, as type: T.Type,
        isCredentialExchange: Bool
    ) -> (result: Result<T, NetworkError>, alert: String?) {
        let status = response.response?.statusCode
        switch response.result {
        case .success(let data):
            if isCredentialExchange, let api = APIErrorPayload.decode(from: data, statusCode: status) {
                return (.failure(.api(statusCode: status ?? 200, code: api.code, message: api.message,
                                      details: .init(payload: api))), nil)
            }
            do { return (.success(try JSONDecoder().decode(type, from: data)), nil) }
            catch { return (.failure(.decodingError), nil) }
        case .failure(let error):
            let api = response.data.flatMap { APIErrorPayload.decode(from: $0, statusCode: status) }
            let message = api?.message ?? response.data.flatMap { self.extractMessage(from: $0) }
            let mapped: NetworkError
            if status == 401 && !isCredentialExchange {
                mapped = .unauthorized
            } else if let status, (400...599).contains(status),
                      isCredentialExchange || api != nil ||
                      (status == 429 && (type == SendVerificationCodeResponse.self || type == ClaimResponse.self)) {
                let details = APIErrorDetails(payload: api, retryAfterSeconds: response.response.flatMap(Self.positiveRetryAfter))
                mapped = .api(statusCode: status, code: api?.code, message: api?.message ?? message, details: details)
            } else {
                mapped = self.handleError(error, response: response.response)
            }
            return (.failure(mapped), message)
        }
    }

    static func payloadLogDescription(
        parameters: [String: Any]?,
        suppressesPayloadLogging: Bool
    ) -> String? {
        guard parameters != nil else { return nil }
        return "<redacted>"
    }

    static func shouldLogPayload(
        suppressesPayloadLogging: Bool
    ) -> Bool {
        false
    }

    private static func appendAccessPair(
        code: String?,
        key: String?,
        to parameters: inout Parameters
    ) {
        guard let pair = AuthAccessPair(code: code, idempotencyKey: key) else {
            return
        }
        pair.requestFields.forEach { field, value in
            parameters[field] = value
        }
    }

    private func requestData(
        endpoint: String,
        method: HTTPMethod = .get,
        parameters: Parameters? = nil,
        encoding: ParameterEncoding = URLEncoding.default,
        accept: String = "application/octet-stream",
        presentsError: Bool = true
    ) -> AnyPublisher<Data, NetworkError> {
        Future<Data, NetworkError> { [weak self] promise in
            Self.onMain {
                guard let self else {
                    promise(.failure(.unknown))
                    return
                }
                let finish = Self.responseCompletion { promise($0) }

                var requestHeaders = self.authorizedHeaders()
                requestHeaders.update(
                    HTTPHeader(name: "Accept", value: accept)
                )
                self.session.request(
                    "\(self.baseURL)\(endpoint)",
                    method: method,
                    parameters: parameters,
                    encoding: encoding,
                    headers: requestHeaders
                )
                .validate()
                .responseData(queue: self.responseDecodeQueue) { response in
                    switch response.result {
                    case .success(let data):
                        finish(.success(data))
                    case .failure(let error):
                        let statusCode = response.response?.statusCode
                        var apiError: APIErrorPayload?
                        if let data = response.data {
                            apiError = APIErrorPayload.decode(
                                from: data,
                                statusCode: statusCode
                            )
                        }

                        if presentsError, let message = apiError?.message {
                            DispatchQueue.main.async { self.presentErrorAlert(message: message) }
                        }

                        if statusCode == 401 {
                            finish(.failure(.unauthorized))
                        } else if statusCode == 403 {
                            finish(.failure(.forbidden))
                        } else if statusCode == 404 {
                            finish(.failure(.notFound))
                        } else if let statusCode,
                                  let apiError,
                                  (400...599).contains(statusCode) {
                            finish(
                                .failure(
                                    .api(
                                        statusCode: statusCode,
                                        code: apiError.code,
                                        message: apiError.message,
                                        details: .init(payload: apiError)
                                    )
                                )
                            )
                        } else {
                            finish(
                                .failure(
                                    self.handleError(
                                        error,
                                        response: response.response
                                    )
                                )
                            )
                        }
                    }
                }
            }
        }
        .eraseToAnyPublisher()
    }

    nonisolated private func extractMessage(from data: Data) -> String? {
        guard
            let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        else { return nil }

        if let message = json["message"] as? String {
            return message
        }

        if
            let dataDict = json["data"] as? [String: Any],
            let message = dataDict["message"] as? String
        {
            return message
        }

        return nil
    }

    nonisolated private func logResponseData(_ data: Data, label: String) {
#if DEBUG
        print("\(label): \(data.count) bytes")
#endif
    }

    private func presentErrorAlert(message: String) {
        if let errorPresenter { errorPresenter(message); return }
        DispatchQueue.main.async {
            guard
                let windowScene = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .first,
                let window = windowScene.windows.first,
                let root = window.rootViewController
            else { return }

            let alert = UIAlertController(title: "Error", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))

            var topController = root
            while let presented = topController.presentedViewController {
                topController = presented
            }

            topController.present(alert, animated: true, completion: nil)
        }
    }

    // MARK: 带包装响应的请求方法
    // MARK: 错误处理
    nonisolated private func handleError(_ error: AFError, response: HTTPURLResponse?) -> NetworkError {
        if let statusCode = response?.statusCode {
            switch statusCode {
            case 401:
                return .unauthorized
            case 403:
                return .forbidden
            case 404:
                return .notFound
            case 400...499:
                return .serverError(statusCode, "Client Error")
            case 500...599:
                return .serverError(statusCode, "Service Error")
            default:
                return .serverError(statusCode, "Unknown Error")
            }
        }

        switch error {
        case .sessionTaskFailed(let error):
            if let urlError = error as? URLError {
                switch urlError.code {
                case .timedOut:
                    return .timeout
                case .notConnectedToInternet:
                    return .networkError(error)
                default:
                    return .networkError(error)
                }
            }
            return .networkError(error)
        default:
            return .networkError(error)
        }
    }

    // MARK: 网络状态监控
    private func startNetworkMonitoring() {
        reachabilityManager?.startListening { [weak self] status in
            DispatchQueue.main.async { [weak self] in
                switch status {
                case .reachable:
                    self?.isConnected = true
                case .notReachable, .unknown:
                    self?.isConnected = false
                }
            }
        }
    }
}

// MARK: 公开的请求方法
extension NetworkManager {

    // MARK: 认证相关API
    /// Deletion proofs must never accompany a business request or follow a redirect.
    func accountDeletion(_ action: AccountDeletionRequest) async throws -> AccountDeletionStatus {
        guard let url = URL(string: baseURL + APIEnvironment.accountDeletionPath) else { throw NetworkError.invalidURL }
        var request = URLRequest(url: url)
        switch action {
        case .verify(let credential):
            request.url = url.appendingPathComponent("verify")
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(credential.fields)
        case .status(let proof):
            request.setValue(proof, forHTTPHeaderField: "X-Account-Proof")
        case let .apply(proof, requestID, _, _), let .restore(proof, requestID):
            var body: [String: Any] = ["request_id": requestID.uuidString.lowercased(), "confirm": true]
            if case let .apply(_, _, session, code) = action {
                if let code, !code.isEmpty { body["apple_authorization_code"] = code }
                request.setValue("Bearer " + session, forHTTPHeaderField: "Authorization")
            } else {
                request.url = url.appendingPathComponent("restore")
            }
            request.httpMethod = "POST"
            request.setValue(proof, forHTTPHeaderField: "X-Account-Proof")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let response = await session.request(request)
            .redirect(using: Redirector(behavior: .doNotFollow))
            .cacheResponse(using: ResponseCacher.doNotCache)
            .serializingData().response
        guard let code = response.response?.statusCode else { throw NetworkError.noData }
        guard code == 200 else {
            let error = response.data.flatMap { APIErrorPayload.decode(from: $0, statusCode: code) }
            throw NetworkError.api(statusCode: code, code: error?.code, message: nil)
        }
        struct Receipt: Decodable { let success: Bool; let data: AccountDeletionStatus }
        guard let bytes = response.value, bytes.count <= 16_384,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: bytes),
              receipt.success, !receipt.data.accountID.isEmpty else { throw NetworkError.decodingError }
        if receipt.data.state != .active {
            guard let deadline = receipt.data.recoverUntil, deadline.hasSuffix("Z"),
                  (try? Date(deadline, strategy: .iso8601)) != nil ||
                  (try? Date(deadline, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) != nil,
                  receipt.data.requestID != nil else { throw NetworkError.decodingError }
        }
        return receipt.data
    }

    func login(identifier: String, password: String) -> AnyPublisher<AuthResponse, NetworkError> {
        if identifier.contains("@") {
            return passwordLogin(parameters: ["email": identifier, "password": password])
        }
        return passwordLogin(parameters: ["credential_type": "phone", "phone": identifier, "password": password])
    }

    private func passwordLogin(parameters: Parameters) -> AnyPublisher<AuthResponse, NetworkError> {
        self.request(
            endpoint: "/api/auth/login",
            method: .post,
            parameters: parameters,
            responseType: AuthResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true,
            isCredentialExchange: true
        )
    }

    func register(
        username: String,
        email: String,
        password: String,
        verificationCode: String? = nil,
        accessCode: String? = nil,
        idempotencyKey: String? = nil
    ) -> AnyPublisher<AuthResponse, NetworkError> {
        var parameters: Parameters = [
            "username": username,
            "email": email,
            "password": password
        ]

        if let verificationCode = verificationCode {
            parameters["verification_code"] = verificationCode
        }
        Self.appendAccessPair(
            code: accessCode,
            key: idempotencyKey,
            to: &parameters
        )

        return self.request(
            endpoint: "/api/auth/register",
            method: .post,
            parameters: parameters,
            responseType: AuthResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true,
            isCredentialExchange: true
        )
    }

    func sendVerificationCode(email: String) -> AnyPublisher<SendVerificationCodeResponse, NetworkError> {
        let parameters: Parameters = [
            "email": email
        ]

        return request(
            endpoint: "/api/auth/send-verification-code",
            method: .post,
            parameters: parameters,
            responseType: SendVerificationCodeResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true
        )
    }

    func googleLogin(
        idToken: String,
        accessCode: String? = nil,
        idempotencyKey: String? = nil
    ) -> AnyPublisher<AuthResponse, NetworkError> {
        var parameters: Parameters = [
            "id_token": idToken
        ]
        Self.appendAccessPair(
            code: accessCode,
            key: idempotencyKey,
            to: &parameters
        )

        return request(
            endpoint: "/api/auth/google-login",
            method: .post,
            parameters: parameters,
            responseType: AuthResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true,
            isCredentialExchange: true
        )
    }

    func verifyToken(
        presentsError: Bool = true
    ) -> AnyPublisher<VerifyTokenResponse, NetworkError> {
        return request(
            endpoint: "/api/auth/verify-token",
            method: .get,
            responseType: VerifyTokenResponse.self,
            presentsError: presentsError
        )
    }

    func logoutCurrentSession(
        presentsError: Bool = false
    ) -> AnyPublisher<AuthActionResponse, NetworkError> {
        request(
            endpoint: "/api/auth/logout",
            method: .post,
            responseType: AuthActionResponse.self,
            presentsError: presentsError
        )
    }

    func getAccess() -> AnyPublisher<AccessResponse, NetworkError> {
        request(
            endpoint: APIEnvironment.AccessRoute.state,
            responseType: AccessResponse.self,
            presentsError: false
        )
    }

    func claimAccess(
        _ input: ClaimInput
    ) -> AnyPublisher<ClaimResponse, NetworkError> {
        let parameters: Parameters = [
            "access_code": input.accessCode,
            "idempotency_key": input.idempotencyKey,
        ]
        return request(
            endpoint: APIEnvironment.AccessRoute.claim,
            method: .post,
            parameters: parameters,
            responseType: ClaimResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true
        )
    }

    func preflightAccessCode(
        _ input: AccessCodePreflightInput
    ) -> AnyPublisher<AccessCodePreflightWireResult, Never> {
        Future<AccessCodePreflightWireResult, Never> { [weak self] promise in
            guard let self else {
                promise(.success(.failure(
                    statusCode: nil,
                    errorCode: nil,
                    retryAfterSeconds: nil
                )))
                return
            }

            let complete: @MainActor @Sendable (Result<AccessCodePreflightWireResult, Never>) -> Void = { promise($0) }
            let url = "\(self.baseURL)\(APIEnvironment.AccessRoute.preflight)"
            let parameters: Parameters = [
                "access_code": input.accessCode,
            ]
            print("请求URL: \(url)")
            print("请求方法: \(HTTPMethod.post.rawValue)")
            print("请求参数: <redacted>")

            self.session.request(
                url,
                method: .post,
                parameters: parameters,
                encoding: JSONEncoding.default,
                headers: self.authorizedHeaders()
            )
            .responseData(queue: .main) { response in
                MainActor.assumeIsolated {
                    let statusCode = response.response?.statusCode
                    let retryAfterSeconds = response.response
                        .flatMap { Self.positiveRetryAfter($0) }

                    guard case .success(let data) = response.result else {
                        print("响应数据: <redacted>")
                        complete(.success(.failure(
                            statusCode: statusCode,
                            errorCode: nil,
                            retryAfterSeconds: retryAfterSeconds
                        )))
                        return
                    }

                    print("响应数据: <redacted>")
                    if let statusCode,
                       (200..<300).contains(statusCode),
                       let decoded = try? JSONDecoder().decode(
                           AccessCodePreflightResponse.self,
                           from: data
                       ),
                       decoded.success {
                        complete(.success(.success(decoded.data)))
                        return
                    }

                    let errorCode = try? JSONDecoder().decode(
                        ErrorResponse.self,
                        from: data
                    ).errorCode
                    complete(.success(.failure(
                        statusCode: statusCode,
                        errorCode: errorCode,
                        retryAfterSeconds: retryAfterSeconds
                    )))
                }
            }
        }
        .eraseToAnyPublisher()
    }

    func resolveCampaign() -> AnyPublisher<CampaignResponse, NetworkError> {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "0.0.0"
        return request(
            endpoint: APIEnvironment.AccessRoute.campaign,
            parameters: ["platform": "ios", "version": version],
            encoding: URLEncoding.default,
            responseType: CampaignResponse.self,
            presentsError: false
        )
    }

    nonisolated private static func positiveRetryAfter(
        _ response: HTTPURLResponse
    ) -> Int? {
        guard let rawValue = response.value(
            forHTTPHeaderField: "Retry-After"
        ),
        let seconds = Int(rawValue),
        seconds > 0 else {
            return nil
        }
        return seconds
    }

    // MARK: 卡片相关API
    func getOwnedLibraryPage(owner: String, session: UInt64, query: String, page: Int,
                             sort: LibrarySortDescriptor) -> AnyPublisher<OwnedLibraryPage, NetworkError> {
        request(
            endpoint: APIEnvironment.cardsPath, method: .get,
            parameters: ["page": page, "per_page": 100, "user_id": owner, "search": query,
                         "sort_by": sort.field.apiName, "sort_order": sort.order.apiName],
            encoding: URLEncoding.default, responseType: OwnedLibraryPage.self,
            presentsError: false, suppressesPayloadLogging: true,
            admission: { AuthManager.shared.cardReadSession == session && AuthManager.shared.currentUser?.id == owner }
        )
    }

    func getCards(page: Int = 1, perPage: Int = 20, tags: String? = nil, search: String? = nil, sortBy: String? = nil, sortOrder: String? = nil) -> AnyPublisher<UserCardsListResponse, NetworkError> {
        var parameters: Parameters = [
            "page": page,
            "per_page": perPage
        ]

        if let tags = tags { parameters["tags"] = tags }
        if let search = search { parameters["search"] = search }
        if let sortBy = sortBy { parameters["sort_by"] = sortBy }
        if let sortOrder = sortOrder { parameters["sort_order"] = sortOrder }

        return request(
            endpoint: APIEnvironment.cardsPath,
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: UserCardsListResponse.self
        )
    }

    func getPublicProfileCards(actorId: String, page: Int = 1, perPage: Int = 20) -> AnyPublisher<UserCardsListResponse, NetworkError> {
        let parameters: Parameters = [
            "page": page,
            "per_page": perPage
        ]

        return request(
            endpoint: "/api/v1/profile/\(actorId)/cards",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: UserCardsListResponse.self
        )
    }

    func getCard(id: String) -> AnyPublisher<CardResponse, NetworkError> {
        return request(
            endpoint: "/api/cards/\(id)",
            method: .get,
            responseType: CardResponse.self
        )
    }

    func createCard(
        _ cardRequest: CreateCardRequest,
        idempotencyKey: String? = nil
    ) -> AnyPublisher<CardResponse, NetworkError> {
        var parameters: Parameters = [
            "content": cardRequest.content,
            "tags": cardRequest.tags ?? []
        ]

        addCardEditingTitle(cardRequest.title, to: &parameters)

        if let isPublic = cardRequest.isPublic {
            parameters["is_public"] = isPublic
        }
        addStructuredEditorParameters(
            contentJSON: cardRequest.contentJSON,
            editorAtmosphere: cardRequest.editorAtmosphere,
            to: &parameters
        )

        return request(
            endpoint: "/api/cards",
            method: .post,
            parameters: parameters,
            headers: idempotencyKey.map { ["Idempotency-Key": $0] },
            responseType: CardResponse.self
        )
    }

    func updateCard(id: String, request: UpdateCardRequest) -> AnyPublisher<CardResponse, NetworkError> {
        var parameters: Parameters = [:]

        addCardEditingTitle(request.title, to: &parameters)
        parameters["content"] = request.content
        if let tags = request.tags { parameters["tags"] = tags }
        addStructuredEditorParameters(
            contentJSON: request.contentJSON,
            editorAtmosphere: request.editorAtmosphere,
            to: &parameters
        )

        return self.request(
            endpoint: "/api/cards/\(id)",
            method: .put,
            parameters: parameters,
            responseType: CardResponse.self
        )
    }

    func deleteCard(id: String, presentsError: Bool = true) -> AnyPublisher<NetworkResponse<CardMessageData>, NetworkError> {
        let session = AuthManager.shared.cardReadSession
        return request(
            endpoint: "/api/cards/\(id)",
            method: .delete,
            encoding: URLEncoding.default,
            responseType: NetworkResponse<CardMessageData>.self,
            presentsError: presentsError
        )
        .handleEvents(receiveOutput: { response in
            if response.success, let session, AuthManager.shared.cardReadSession == session {
                NotificationCenter.default.post(name: .cardReadInvalidated, object: id)
            }
        })
        .eraseToAnyPublisher()
    }

    func searchCards(_ request: SearchRequest) -> AnyPublisher<SearchResponse, NetworkError> {
        var parameters: Parameters = [
            "search": request.query,
            "page": request.page ?? 1,
            "per_page": request.perPage ?? 20
        ]

        if let sortBy = request.sortBy { parameters["sort_by"] = sortBy }
        if let sortOrder = request.sortOrder { parameters["sort_order"] = sortOrder }
        if let tags = request.tags, !tags.isEmpty {
            parameters["tags"] = tags.joined(separator: ",")
        }

        return self.request(
            endpoint: "/api/cards",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: SearchResponse.self
        )
    }
    func restoreCard(cardId: String) -> AnyPublisher<NetworkResponse<CreateCardData>, NetworkError> {
        return self.request(
            endpoint: "/api/cards/trash/\(cardId)/restore",
            method: .post,
            responseType: NetworkResponse<CreateCardData>.self
        )
    }
    // MARK: 生成相关卡片
    func generateRelatedCards(cardId: String, requestKey: UUID) -> AnyPublisher<GenerateRelatedCardsResponse, NetworkError> {
        return self.request(
            endpoint: "/api/v1/assets/\(cardId)/spark",
            method: .post,
            headers: ["Idempotency-Key": requestKey.uuidString.lowercased()],
            responseType: GenerateRelatedCardsResponse.self
        )
    }

    func triggerSpark(cardId: String, parentActivityId: String?, requestKey: UUID, admission: (@MainActor @Sendable () -> Bool)? = nil) -> AnyPublisher<NetworkResponse<SparkRunData>, NetworkError> {
        let parameters = parentActivityId.map { ["parent_activity_id": $0] }

        return self.request(
            endpoint: "/api/v1/assets/\(cardId)/spark",
            method: .post,
            parameters: parameters,
            headers: ["Idempotency-Key": requestKey.uuidString.lowercased()],
            responseType: NetworkResponse<SparkRunData>.self,
            presentsError: false,
            admission: admission
        )
    }

    func getSparkCard(id: String, admission: (@MainActor @Sendable () -> Bool)? = nil) -> AnyPublisher<NetworkResponse<RelatedCard>, NetworkError> {
        return self.request(
            endpoint: "/api/cards/\(id)",
            method: .get,
            responseType: NetworkResponse<RelatedCard>.self,
            presentsError: false,
            admission: admission
        )
    }

    func getSparkHistory(cardId: String, offset: Int = 0, limit: Int = 20, admission: (@MainActor @Sendable () -> Bool)? = nil) -> AnyPublisher<NetworkResponse<SparkHistoryResponse>, NetworkError> {
        let parameters: Parameters = [
            "offset": offset,
            "limit": limit
        ]

        return self.request(
            endpoint: "/api/v1/assets/\(cardId)/spark/history",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: NetworkResponse<SparkHistoryResponse>.self,
            presentsError: false,
            admission: admission
        )
    }

    func getSparkMore(cardId: String, cursor: String? = nil, limit: Int = 20, admission: (@MainActor @Sendable () -> Bool)? = nil) -> AnyPublisher<NetworkResponse<SparkMoreResponse>, NetworkError> {
        var parameters: Parameters = [
            "limit": limit
        ]
        if let cursor = cursor, !cursor.isEmpty {
            parameters["cursor"] = cursor
        }

        return self.request(
            endpoint: "/api/v1/assets/\(cardId)/spark/more",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: NetworkResponse<SparkMoreResponse>.self,
            presentsError: false,
            admission: admission
        )
    }

    func getSparkActivityResults(activityId: String, admission: (@MainActor @Sendable () -> Bool)? = nil) -> AnyPublisher<NetworkResponse<SparkActivityResultsResponse>, NetworkError> {
        return self.request(
            endpoint: "/api/v1/spark/activities/\(activityId)/results",
            method: .get,
            encoding: URLEncoding.default,
            responseType: NetworkResponse<SparkActivityResultsResponse>.self,
            presentsError: false,
            admission: admission
        )
    }

    // MARK: 更新卡片
    func updateCard(cardId: String, request: UpdateCardRequest) -> AnyPublisher<CardResponse, NetworkError> {
        var parameters: Parameters = [
            "content": request.content,
            "tags": request.tags ?? []
        ]
        addCardEditingTitle(request.title, to: &parameters)
        addStructuredEditorParameters(
            contentJSON: request.contentJSON,
            editorAtmosphere: request.editorAtmosphere,
            to: &parameters
        )

        return self.request(
            endpoint: "/api/cards/\(cardId)",
            method: .put,
            parameters: parameters,
            responseType: CardResponse.self
        )
    }

    func updateCardForEditing(
        cardId: String,
        title: String?,
        content: String,
        contentJSON: String? = nil,
        editorAtmosphere: String? = nil,
        tags: [String]
    ) -> AnyPublisher<CardResponse, NetworkError> {
        var parameters: Parameters = [
            "content": content,
            "tags": tags
        ]
        addCardEditingTitle(title, to: &parameters)
        addStructuredEditorParameters(
            contentJSON: contentJSON,
            editorAtmosphere: editorAtmosphere,
            to: &parameters
        )

        return request(
            endpoint: "/api/cards/\(cardId)",
            method: .put,
            parameters: parameters,
            responseType: CardResponse.self,
            presentsError: false
        )
    }

    private func addCardEditingTitle(
        _ value: String?,
        to parameters: inout Parameters
    ) {
        guard let title = CardEditingTitle.normalized(value) else { return }
        parameters["title"] = title
    }

    private func addStructuredEditorParameters(
        contentJSON: String?,
        editorAtmosphere: String?,
        to parameters: inout Parameters
    ) {
        if let contentJSON,
           !contentJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parameters["content_json"] = contentJSON
        }
        if let editorAtmosphere {
            parameters["editor_atmosphere"] = editorAtmosphere
        }
    }

    func aiConsent(admission: @escaping @MainActor @Sendable () -> Bool) async throws -> AIConsentChoice {
        let result = try await Self.firstValue(request(
            endpoint: APIEnvironment.aiConsentPath, headers: ["Cache-Control": "no-cache"],
            responseType: NetworkResponse<AIConsentChoice>.self, presentsError: false, admission: admission
        ))
        guard result?.success == true, let choice = result?.data else { throw NetworkError.decodingError }
        return choice
    }

    func updateAIConsent(_ change: AIConsentChange,
                         admission: @escaping @MainActor @Sendable () -> Bool) async throws -> AIConsentReceipt {
        let result = try await Self.firstValue(request(
            endpoint: APIEnvironment.aiConsentPath, method: .put, parameters: try encodedParameters(change),
            responseType: NetworkResponse<AIConsentReceipt>.self, presentsError: false, admission: admission
        ))
        guard result?.success == true, let receipt = result?.data else { throw NetworkError.decodingError }
        return receipt
    }

    func clearHistory(_ command: ChatClearCommand) async throws -> ChatClearReceipt {
        let result = try await Self.firstValue(request(
            endpoint: APIEnvironment.clearChatPath(command.conversationID), method: .post,
            parameters: ["through_message_id": command.throughMessageID],
            headers: ["Idempotency-Key": command.requestID.uuidString.lowercased()],
            responseType: NetworkResponse<ChatClearReceipt>.self,
            presentsError: false, admission: captureSessionCheck()
        ))
        guard result?.success == true, let receipt = result?.data, receipt.confirms(command) else {
            throw NetworkError.decodingError
        }
        return receipt
    }

    // MARK: 获取对话列表
    func getConversations() -> AnyPublisher<ConversationsResponse, NetworkError> {
        return self.request(
            endpoint: "/api/chats/conversations",
            method: .get,
            headers: ["Cache-Control": "no-cache"],
            responseType: ConversationsResponse.self
        )
    }

    // MARK: 发起会话
    func createConversation(request: CreateConversationRequest) -> AnyPublisher<CreateConversationResponse, NetworkError> {
        let parameters: Parameters = [
            "participant_actor_id": request.participantId
        ]

        return self.request(
            endpoint: "/api/chats/conversations",
            method: .post,
            parameters: parameters,
            responseType: CreateConversationResponse.self
        )
    }

    // MARK: 获取聊天详情
    func getConversationDetail(conversationId: String) -> AnyPublisher<ChatDetailResponse, NetworkError> {
        return self.request(
            endpoint: "/api/chats/conversations/\(conversationId)",
            method: .get,
            headers: ["Cache-Control": "no-cache"],
            responseType: ChatDetailResponse.self
        )
    }

    // MARK: 获取消息列表
    func getMessages(conversationId: String, page: Int = 1, perPage: Int = 20) -> AnyPublisher<MessagesListResponse, NetworkError> {

        let parameters: Parameters = [
            "page": page,
            "per_page": perPage
        ]

        return self.request(
            endpoint: "/api/chats/conversations/\(conversationId)/messages",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            headers: ["Cache-Control": "no-cache"],
            responseType: MessagesListResponse.self
        )
    }

    // MARK: - 发送消息
    func sendMessage(conversationId: String, request: SendMessageRequest) -> AnyPublisher<SendMessageResponse, NetworkError> {
        var parameters: Parameters = [
            "content": request.content,
            "message_type": "text"
        ]

        if let attachedCardId = request.attachedCardId {
            parameters["referenced_asset_id"] = attachedCardId
        }

        return self.request(
            endpoint: "/api/chats/conversations/\(conversationId)/messages",
            method: .post,
            parameters: parameters,
            headers: ["Idempotency-Key": request.idempotencyKey.uuidString.lowercased()],
            responseType: SendMessageResponse.self,
            presentsError: false
        )
    }

    // MARK: - 恢复 Chora 回复
    func retryAgentReply(
        conversationId: String,
        sourceMessageId: String
    ) -> AnyPublisher<AgentReplyRetryResponse, NetworkError> {
        Deferred { [weak self] () -> AnyPublisher<AgentReplyRetryResponse, NetworkError> in
            guard let self else {
                return Fail(error: NetworkError.unknown)
                    .eraseToAnyPublisher()
            }
            return self.request(
                endpoint: "/api/chats/conversations/\(conversationId)/messages/\(sourceMessageId)/agent-reply/retry",
                method: .post,
                responseType: AgentReplyRetryResponse.self
            )
        }
        .eraseToAnyPublisher()
    }

    // MARK: - 订阅会话事件
    func streamConversationEvents(
        conversationId: String,
        lastEventID: String?
    ) -> AnyPublisher<ChatConversationEvent, NetworkError> {
        Deferred { [weak self] () -> AnyPublisher<ChatConversationEvent, NetworkError> in
            guard let self else {
                return Fail(error: NetworkError.unknown).eraseToAnyPublisher()
            }

            let subject = PassthroughSubject<ChatConversationEvent, NetworkError>()
            let parser = LockedChatEventParser()
            var headers = self.authorizedHeaders(
                extra: ["Accept": "text/event-stream"]
            )
            if let lastEventID = lastEventID?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !lastEventID.isEmpty {
                headers.update(
                    HTTPHeader(name: "Last-Event-ID", value: lastEventID)
                )
            }

            let request = self.session.streamRequest(
                "\(self.baseURL)/api/chats/conversations/\(conversationId)/events",
                method: .get,
                headers: headers
            )
            .validate()

            let deliver: @MainActor @Sendable ([ChatConversationEvent]) -> Void = { events in
                events.forEach(subject.send)
            }
            let finish: @MainActor @Sendable (AFError?, HTTPURLResponse?) -> Void = { [weak self] error, response in
                guard let self else { return }
                if let error, !error.isExplicitlyCancelledError {
                    subject.send(completion: .failure(self.handleError(error, response: response)))
                } else {
                    subject.send(completion: .finished)
                }
            }

            // Use the existing serial response queue so incremental parsing and
            // frame order stay together. Only immutable events cross to UI state.
            request.responseStream(on: self.responseDecodeQueue) { stream in
                switch stream.event {
                case .stream(.success(let data)):
                    let events = parser.append(data)
                    guard !events.isEmpty else { return }
                    DispatchQueue.main.async { deliver(events) }
                case .stream(.failure):
                    break
                case .complete(let completion):
                    DispatchQueue.main.async { finish(completion.error, completion.response) }
                }
            }

            return subject
                .handleEvents(receiveCancel: { request.cancel() })
                .eraseToAnyPublisher()
        }
        .eraseToAnyPublisher()
    }

    // MARK: - 获取兴趣类别
    func getInterests(
        presentsError: Bool = true,
        admission: (@MainActor @Sendable () -> Bool)? = nil
    ) -> AnyPublisher<InterestsResponse, NetworkError> {
        return self.request(
            endpoint: "/api/v1/profile/interests/options",
            method: .get,
            responseType: InterestsResponse.self,
            presentsError: presentsError,
            admission: admission
        )
    }

    // MARK: - 获取当前用户兴趣
    func getUserInterests(
        presentsError: Bool = true,
        admission: (@MainActor @Sendable () -> Bool)? = nil
    ) -> AnyPublisher<SaveUserInterestsResponse, NetworkError> {
        self.request(
            endpoint: "/api/v1/profile/interests",
            method: .get,
            responseType: SaveUserInterestsResponse.self,
            presentsError: presentsError,
            admission: admission
        )
    }

    // MARK: - 保存用户兴趣
    func saveUserInterests(
        request: SaveUserInterestsRequest,
        presentsError: Bool = true,
        admission: (@MainActor @Sendable () -> Bool)? = nil
    ) -> AnyPublisher<SaveUserInterestsResponse, NetworkError> {
        let parameters: Parameters = [
            "domains": request.domains
        ]

        return self.request(
            endpoint: "/api/v1/profile/interests",
            method: .put,
            parameters: parameters,
            responseType: SaveUserInterestsResponse.self,
            presentsError: presentsError,
            admission: admission
        )
    }

    func getRecommendedCards(limit: Int = 10, refreshToken: String? = nil) -> AnyPublisher<CardsListResponse, NetworkError> {
        var parameters: Parameters = [
            "limit": limit
        ]
        if let refreshToken = refreshToken, !refreshToken.isEmpty {
            parameters["refresh_token"] = refreshToken
        }

        return request(
            endpoint: "/api/v1/explore/recommended",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: CardsListResponse.self
        )
    }

    // MARK: - 卡片点赞相关API
    func likeCard(
        cardId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<NetworkResponse<LikeResponseData>, NetworkError> {
        let parameters: Parameters = [
            "asset_id": cardId
        ]

        return request(
            endpoint: "/api/v1/actors/me/likes",
            method: .post,
            parameters: parameters,
            responseType: NetworkResponse<LikeResponseData>.self,
            presentsError: presentsError
        )
    }

    func unlikeCard(
        cardId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<NetworkResponse<EmptyResponseData>, NetworkError> {
        return request(
            endpoint: "/api/v1/actors/me/likes/\(cardId)",
            method: .delete,
            responseType: NetworkResponse<EmptyResponseData>.self,
            presentsError: presentsError
        )
    }

    // MARK: - 收藏相关API
    func favoriteCard(
        cardId: String,
        sparkActivityId: String? = nil,
        presentsError: Bool = true
    ) -> AnyPublisher<NetworkResponse<FavoriteResponseData>, NetworkError> {
        let generation = AuthManager.shared.sessionGeneration
        var parameters: Parameters = ["asset_id": cardId]
        if let sparkActivityId, !sparkActivityId.isEmpty {
            parameters["spark_activity_id"] = sparkActivityId
        }

        let receipt = request(
            endpoint: "/api/v1/actors/me/favorites",
            method: .post,
            parameters: parameters,
            responseType: NetworkResponse<FavoriteResponseData>.self,
            presentsError: presentsError
        )
        return currentFavoriteReceipt(receipt, generation: generation)
    }

    func unfavoriteCard(
        cardId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<NetworkResponse<EmptyResponseData>, NetworkError> {
        let generation = AuthManager.shared.sessionGeneration
        let receipt = request(
            endpoint: "/api/v1/actors/me/favorites/\(cardId)",
            method: .delete,
            encoding: URLEncoding.default,
            responseType: NetworkResponse<EmptyResponseData>.self,
            presentsError: presentsError
        )
        return currentFavoriteReceipt(receipt, generation: generation)
    }

    private func currentFavoriteReceipt<T>(
        _ receipt: AnyPublisher<T, NetworkError>, generation: UInt64
    ) -> AnyPublisher<T, NetworkError> {
        receipt
            .receive(on: DispatchQueue.main)
            .tryMap { value in
                guard AuthManager.shared.sessionGeneration == generation else { throw NetworkError.unauthorized }
                return value
            }
            .mapError { ($0 as? NetworkError) ?? .unknown }
            .eraseToAnyPublisher()
    }

    func getDiscoveryPath(
        cardId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<NetworkResponse<DiscoveryPathData>, NetworkError> {
        request(
            endpoint: "/api/v1/actors/me/favorites/\(cardId)/discovery-path",
            method: .get,
            parameters: ["include": "cards"],
            encoding: URLEncoding.default,
            responseType: NetworkResponse<DiscoveryPathData>.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }



    // MARK: 卡片链接相关API
    func getUserAllLinks(limit: Int = 50) -> AnyPublisher<NetworkResponse<ListMyLinksData>, NetworkError> {
        let parameters: Parameters = [
            "page": 1,
            "per_page": limit
        ]

        return request(
            endpoint: "/api/cards/links",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: NetworkResponse<ListMyLinksData>.self
        )
    }

    // MARK: - 获取用户所有卡片
    func getUserAllCards(searchType: String = "all", search: String = "", limit: Int = 20, cardId: String? = nil) -> AnyPublisher<UserAllCardsResponse, NetworkError> {
        var parameters: Parameters = [
            "search_type": searchType,
            "search": search,
            "limit": limit
        ]

        if let cardId = cardId {
            parameters["card_id"] = cardId
        }

        return request(
            endpoint: "/api/cards/user-all-cards",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: UserAllCardsResponse.self
        )
    }

    func createCardLink(
        cardId: String, reques: LinkRequest, presentsError: Bool = false
    ) async throws -> LinkResponse {
        try await performLinkWrite(operation: .link, sourceID: cardId, targetID: reques.linkedCardId,
            noteLinkID: nil, responseType: LinkResponse.self) { response in
            guard response.success, let state = NoteLinkWriteReceipt.State(rawValue: response.data.state) else {
                throw NetworkError.decodingError
            }
            return NoteLinkWriteReceipt(requestID: response.data.clientRequestID,
                sourceID: response.data.cardId, targetID: response.data.linkedCardId, noteLinkID: response.data.linkId,
                activityID: response.data.activityID, actionLogID: response.data.actionLogID, state: state)
        }
    }

    func deleteCardLink(cardId: String, linkedCardId: String, noteLinkID: String) async throws -> NetworkResponse<DeleteLinkData> {
        try await performLinkWrite(operation: .unlink, sourceID: cardId, targetID: linkedCardId,
            noteLinkID: noteLinkID, responseType: NetworkResponse<DeleteLinkData>.self) { response in
            guard response.success, let data = response.data, data.removed else { throw NetworkError.decodingError }
            return NoteLinkWriteReceipt(requestID: data.clientRequestID, sourceID: data.sourceAssetId,
                targetID: data.targetAssetId, noteLinkID: data.noteLinkID,
                activityID: data.activityId, actionLogID: data.actionLogId, state: .ended)
        }
    }

    private struct LinkFailureEnvelope: Decodable {
        struct Failure: Decodable { let code: String?; let reason: String?; let message: String? }
        let error: Failure?
    }

    private func performLinkWrite<Response: Codable & Sendable>(
        operation: NoteLinkWriteAttempt.Operation, sourceID: String, targetID: String, noteLinkID: String?,
        responseType: Response.Type, receipt: (Response) throws -> NoteLinkWriteReceipt
    ) async throws -> Response {
        guard let journal = linkWriteJournal else { throw NetworkError.encodingError }
        guard let actorID = AuthManager.shared.currentUser?.id else { throw NetworkError.unauthorized }
        let scope = NoteStoreScope(actorID: actorID, environmentID: baseURL)
        let (token, generation) = try noteSyncCredentials(scope)
        let attempt = try await journal.begin(apiBaseURL: baseURL, actorID: actorID, operation: operation,
            sourceID: sourceID, targetID: targetID, noteLinkID: noteLinkID)
        try checkNoteSyncSession(scope, token: token, generation: generation)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard let source = attempt.sourceID.addingPercentEncoding(withAllowedCharacters: allowed),
              let target = attempt.targetID.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw NetworkError.invalidURL
        }
        let path = operation == .link ? "/api/cards/\(source)/links" : "/api/cards/\(source)/links/\(target)"
        guard var components = URLComponents(string: baseURL + path) else { throw NetworkError.invalidURL }
        if operation == .unlink { components.queryItems = [URLQueryItem(name: "note_link_id", value: attempt.noteLinkID)] }
        guard let url = components.url else { throw NetworkError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = operation == .link ? "POST" : "DELETE"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(attempt.requestID, forHTTPHeaderField: "Idempotency-Key")
        if operation == .link {
            request.httpBody = try JSONEncoder().encode(["linked_card_id": attempt.targetID, "link_type": "MANUAL"])
        }
        let response = await session.request(request).redirect(using: Redirector(behavior: .doNotFollow)).serializingData().response
        try checkNoteSyncSession(scope, token: token, generation: generation)
        guard let status = response.response?.statusCode else { throw NetworkError.networkError(response.error ?? AFError.explicitlyCancelled) }
        guard (200..<300).contains(status) else {
            let failure = response.data.flatMap { try? JSONDecoder().decode(LinkFailureEnvelope.self, from: $0).error }
            if status == 409, let reason = failure?.reason {
                try await journal.reject(attempt, reason: reason)
                try checkNoteSyncSession(scope, token: token, generation: generation)
            }
            if status == 401 { throw NetworkError.unauthorized }
            throw NetworkError.api(statusCode: status, code: failure?.reason ?? failure?.code, message: failure?.message)
        }
        guard response.error == nil, let bytes = response.value else { throw NetworkError.noData }
        let value = try JSONDecoder().decode(Response.self, from: bytes)
        let confirmed = try receipt(value)
        try await journal.complete(attempt, receipt: confirmed)
        try checkNoteSyncSession(scope, token: token, generation: generation)
        // Detach both directions before any waiter can reenter after the receipt.
        let oldLinks = [attempt.sourceID, attempt.targetID].compactMap { linkReads.invalidate($0) }
        oldLinks.forEach { $0.cancel(.networkError(ChangedLinkSnapshot())) }
        if !oldLinks.isEmpty { finishCancelledRead() }
        guard attempt.noteLinkID == noteLinkID, operation != .link || confirmed.state == .active else {
            throw NetworkError.api(statusCode: 409, code: "link_previous_request_recovered", message: "The earlier link request was recovered. Refresh and retry your current change.")
        }
        return value
    }

    // MARK: 卡片Pin相关API
    func getUserPinnedCards(limit: Int = 50) -> AnyPublisher<CardsListResponse, NetworkError> {
        let parameters: Parameters = [
            "page": 1,
            "per_page": limit
        ]

        return request(
            endpoint: "/api/cards/pins",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: CardsListResponse.self
        )
    }

    func pinCard(cardId: String) -> AnyPublisher<PinResponse, NetworkError> {
        return request(
            endpoint: "/api/cards/\(cardId)/pin",
            method: .post,
            encoding: URLEncoding.default,
            responseType: PinResponse.self
        )
    }

    func unpinCard(cardId: String) -> AnyPublisher<PinResponse, NetworkError> {
        return request(
            endpoint: "/api/cards/\(cardId)/pin",
            method: .delete,
            responseType: PinResponse.self
        )
    }

    // MARK: 用户相关API
    func getCurrentUserProfile() -> AnyPublisher<UserProfileResponse, NetworkError> {
        return request(
            endpoint: "/api/v1/profile/me",
            method: .get,
            responseType: UserProfileResponse.self
        )
    }

    func getUserProfile(
        actorId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<UserProfileResponse, NetworkError> {
        return request(
            endpoint: "/api/v1/profile/\(actorId)",
            method: .get,
            responseType: UserProfileResponse.self,
            presentsError: presentsError
        )
    }

    func uploadAvatar(imageData: Data) -> AnyPublisher<AvatarUploadResponse, NetworkError> {
        uploadProfileImage(
            imageData: imageData,
            endpoint: "/api/v1/profile/me/avatar",
            fieldName: "avatar",
            fileName: "avatar.jpg"
        )
    }

    func uploadProfileBackground(imageData: Data) -> AnyPublisher<AvatarUploadResponse, NetworkError> {
        uploadProfileImage(
            imageData: imageData,
            endpoint: "/api/v1/profile/me/background",
            fieldName: "background",
            fileName: "background.jpg"
        )
    }

    private func uploadProfileImage(
        imageData: Data,
        endpoint: String,
        fieldName: String,
        fileName: String
    ) -> AnyPublisher<AvatarUploadResponse, NetworkError> {
        return Future<AvatarUploadResponse, NetworkError> { [weak self] promise in
            Self.onMain {
                guard let self = self else {
                    promise(.failure(.unknown))
                    return
                }
                let finish = Self.responseCompletion { result in
                    self.isLoading = false
                    promise(result)
                }

                let url = "\(self.baseURL)\(endpoint)"
                let headers = self.authorizedHeaders()

                self.isLoading = true

                self.session.upload(
                    multipartFormData: { multipartFormData in
                        multipartFormData.append(
                            imageData,
                            withName: fieldName,
                            fileName: fileName,
                            mimeType: "image/jpeg"
                        )
                    },
                    to: url,
                    method: .put,
                    headers: headers
                )
                .validate()
                .responseData(queue: self.responseDecodeQueue) { response in
                    switch response.result {
                    case .success(let data):
                        do {
                            let uploadResponse = try JSONDecoder().decode(AvatarUploadResponse.self, from: data)
                            finish(.success(uploadResponse))
                        } catch {
                            finish(.failure(.decodingError))
                        }
                    case .failure(let error):
                        let networkError = self.handleError(error, response: response.response)
                        finish(.failure(networkError))
                    }
                }
            }
        }
        .eraseToAnyPublisher()
    }
    func getUserCredit(
        presentsError: Bool = false
    ) -> AnyPublisher<NetworkResponse<CreditBalanceData>, NetworkError> {
        return request(
            endpoint: "/api/v1/credits/balance",
            method: .get,
            responseType: NetworkResponse<CreditBalanceData>.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func getCreditLedger(
        cursor: String? = nil,
        limit: Int = 20,
        presentsError: Bool = false
    ) -> AnyPublisher<CreditLedgerResponse, NetworkError> {
        var parameters: Parameters = ["limit": limit]
        if let cursor, !cursor.isEmpty {
            parameters["cursor"] = cursor
        }
        return request(
            endpoint: "/api/v1/credits/ledger",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: CreditLedgerResponse.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func getUserStats() -> AnyPublisher<StatsResponse, NetworkError> {
        return request(
            endpoint: "/api/v1/profile/me/stats",
            method: .get,
            responseType: StatsResponse.self
        )
    }

    func getPrivacySettings(
        presentsError: Bool = false
    ) -> AnyPublisher<NetworkResponse<PrivacySettingsData>, NetworkError> {
        request(
            endpoint: "/api/v1/profile/me/privacy",
            method: .get,
            responseType: NetworkResponse<PrivacySettingsData>.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func updatePrivacySetting(
        _ setting: PrivacySetting,
        enabled: Bool,
        presentsError: Bool = false
    ) -> AnyPublisher<NetworkResponse<PrivacySettingsData>, NetworkError> {
        request(
            endpoint: "/api/v1/profile/me/privacy",
            method: .put,
            parameters: [setting.rawValue: enabled],
            responseType: NetworkResponse<PrivacySettingsData>.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func getTopUsers() -> AnyPublisher<TopUsersResponse, NetworkError> {
        return request(
            endpoint: "/api/v1/credits/leaderboard",
            method: .get,
            responseType: TopUsersResponse.self
        )
    }
    func checkFavoriteStatus(cardIds: String) -> AnyPublisher<NetworkResponse<[String: Bool]>, NetworkError> {
        let parameters: Parameters = [
            "asset_ids": cardIds.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        ]

        return request(
            endpoint: "/api/v1/actors/me/favorites/status",
            method: .post,
            parameters: parameters,
            responseType: NetworkResponse<[String: Bool]>.self
        )
    }

    func getFollowersList(
        actorId: String,
        cursor: String? = nil,
        limit: Int = 20,
        presentsError: Bool = true
    ) -> AnyPublisher<FollowListResponse, NetworkError> {
        var parameters: Parameters = [
            "limit": limit
        ]
        if let cursor = cursor, !cursor.isEmpty {
            parameters["cursor"] = cursor
        }

        return request(
            endpoint: "/api/v1/actors/\(actorId)/followers",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: FollowListResponse.self,
            presentsError: presentsError
        )
    }

    func getFollowingList(
        actorId: String,
        cursor: String? = nil,
        limit: Int = 20,
        presentsError: Bool = true
    ) -> AnyPublisher<FollowListResponse, NetworkError> {
        var parameters: Parameters = [
            "limit": limit
        ]
        if let cursor = cursor, !cursor.isEmpty {
            parameters["cursor"] = cursor
        }

        return request(
            endpoint: "/api/v1/actors/\(actorId)/following",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: FollowListResponse.self,
            presentsError: presentsError
        )
    }
    // MARK: - 文件上传API
    func uploadCardMedia(
        data: Data,
        filename: String,
        mimeType: String
    ) -> AnyPublisher<UploadResponse, NetworkError> {
        Future<UploadResponse, NetworkError> { [weak self] promise in
            Self.onMain {
                guard let self else {
                    promise(.failure(.unknown))
                    return
                }
                let finish = Self.responseCompletion { result in
                    self.isLoading = false
                    promise(result)
                }

                var headers = HTTPHeaders()
                if let token = self.authToken {
                    headers.add(.authorization(bearerToken: token))
                }

                self.isLoading = true

                self.session.upload(
                    multipartFormData: { form in
                        form.append(
                            data,
                            withName: "file",
                            fileName: filename,
                            mimeType: mimeType
                        )
                        form.append(Data("inline".utf8), withName: "kind")
                    },
                    to: "\(self.baseURL)/api/v1/media/upload",
                    headers: headers
                )
                .validate()
                .responseData(queue: self.responseDecodeQueue) { response in
                    switch response.result {
                    case .success(let responseData):
                        do {
                            let upload = try JSONDecoder().decode(
                                UploadResponse.self,
                                from: responseData
                            )
                            guard upload.success else {
                                finish(.failure(.serverError(0, upload.message)))
                                return
                            }
                            finish(.success(upload))
                        } catch {
                            finish(.failure(.decodingError))
                        }
                    case .failure(let error):
                        finish(.failure(
                            self.handleError(error, response: response.response)
                        ))
                    }
                }
            }
        }
        .eraseToAnyPublisher()
    }

    func uploadFile(data: Data, filename: String, mimeType: String, assetId: String, kind: String = "background") -> AnyPublisher<UploadResponse, NetworkError> {
        return Future<UploadResponse, NetworkError> { [weak self] promise in
            Self.onMain {
                guard let self = self else {
                    promise(.failure(.unknown))
                    return
                }
                let finish = Self.responseCompletion { result in
                    self.isLoading = false
                    promise(result)
                }

                let url = "\(self.baseURL)/api/v1/media/upload"

                print("文件大小: \(data.count) bytes")
                print("MIME类型: \(mimeType)")
                print("上传类型: \(kind)")

                var headers = HTTPHeaders()
                if let token = self.authToken {
                    headers.add(.authorization(bearerToken: token))
                    print("认证Token: <redacted>")
                }

                self.isLoading = true

                self.session.upload(
                    multipartFormData: { multipartFormData in
                        multipartFormData.append(data, withName: "file", fileName: filename, mimeType: mimeType)
                        multipartFormData.append(Data(assetId.utf8), withName: "asset_id")
                        multipartFormData.append(Data(kind.utf8), withName: "kind")
                    },
                    to: url,
                    headers: headers
                )
                .validate()
                .responseData(queue: self.responseDecodeQueue) { response in
                    if let httpResponse = response.response {
                        print("文件上传响应状态码: \(httpResponse.statusCode)")
                    }

                    switch response.result {
                    case .success(let data):
                        self.logResponseData(data, label: "upload response")

                        do {
                            let uploadResponse = try JSONDecoder().decode(UploadResponse.self, from: data)
                            if uploadResponse.success {
                                finish(.success(uploadResponse))
                            } else {
                                finish(.failure(.serverError(0, uploadResponse.message)))
                            }
                        } catch {
                            finish(.failure(.decodingError))
                        }

                    case .failure(let error):
                        let networkError = self.handleError(error, response: response.response)
                        finish(.failure(networkError))
                    }
                }
            }
        }
        .eraseToAnyPublisher()
    }

    // MARK: 通知相关API
    func getNotificationInbox(
        _ request: GetNotificationsRequest,
        presentsError: Bool = false
    ) -> AnyPublisher<NotificationInboxResponse, NetworkError> {
        let parameters: Parameters = [
            "page": request.page,
            "per_page": request.perPage
        ]

        return self.request(
            endpoint: "/api/notifications",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: NotificationInboxResponse.self,
            presentsError: presentsError
        )
    }

    func markAllNotificationsRead() -> AnyPublisher<SuccessResponse, NetworkError> {
        request(
            endpoint: APIEnvironment.readAllNotificationsPath,
            method: .patch,
            responseType: SuccessResponse.self,
            presentsError: false
        )
    }

    func markNotificationRead(
        notificationId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<SuccessResponse, NetworkError> {
        return self.request(
            endpoint: "/api/notifications/\(notificationId)/read",
            method: .patch,
            responseType: SuccessResponse.self,
            presentsError: presentsError
        )
    }

    // MARK: 邀请码相关API
    func useInvitationCode(
        _ request: UseInvitationRequest,
        presentsError: Bool = false
    ) -> AnyPublisher<InvitationRedeemResponse, NetworkError> {
        let parameters: Parameters = [
            "code": request.code
        ]

        return self.request(
            endpoint: "/api/invitations/redeem",
            method: .post,
            parameters: parameters,
            responseType: InvitationRedeemResponse.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func getUserGroup(
        presentsError: Bool = false
    ) -> AnyPublisher<InvitationReferralResponse, NetworkError> {
        return self.request(
            endpoint: "/api/invitations/referral",
            method: .get,
            responseType: InvitationReferralResponse.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func validateInvitationCode(
        _ request: ValidateInvitationRequest,
        presentsError: Bool = false
    ) -> AnyPublisher<InvitationValidateResponse, NetworkError> {
        let parameters: Parameters = [
            "code": request.code
        ]

        return self.request(
            endpoint: "/api/invitations/validate",
            method: .post,
            parameters: parameters,
            responseType: InvitationValidateResponse.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func trackInvitationClick(_ request: InvitationTrackRequest) -> AnyPublisher<InvitationTrackResponse, NetworkError> {
        var parameters: Parameters = [
            "code": request.code
        ]
        if let deviceFingerprint = request.deviceFingerprint {
            parameters["device_fingerprint"] = deviceFingerprint
        }

        return self.request(
            endpoint: "/api/invitations/track",
            method: .post,
            parameters: parameters,
            responseType: InvitationTrackResponse.self,
            suppressesPayloadLogging: true
        )
    }

    func getInvitationRecords(
        page: Int = 1,
        limit: Int = 20,
        status: String? = nil,
        presentsError: Bool = false
    ) -> AnyPublisher<InvitationRecordsResponse, NetworkError> {
        var parameters: Parameters = [
            "page": page,
            "limit": limit
        ]
        if let status = status {
            parameters["status"] = status
        }

        return self.request(
            endpoint: "/api/invitations/records",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: InvitationRecordsResponse.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func getInvitationRewards(
        page: Int = 1,
        limit: Int = 20,
        presentsError: Bool = false
    ) -> AnyPublisher<InvitationRewardsResponse, NetworkError> {
        let parameters: Parameters = [
            "page": page,
            "limit": limit
        ]

        return self.request(
            endpoint: "/api/invitations/rewards",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: InvitationRewardsResponse.self,
            presentsError: presentsError,
            suppressesPayloadLogging: true
        )
    }

    func healthCheck() -> AnyPublisher<HealthResponse, NetworkError> {
        return request(
            endpoint: "/health",
            method: .get,
            responseType: HealthResponse.self
        )
    }
    // MARK: 评论相关API
    func getComments(cardId: String, page: Int = 1, perPage: Int = 20, completion: @escaping (Result<CommentListResponse, NetworkError>) -> Void) {
        let parameters: Parameters = [
            "per_page": perPage,
            "page": page
        ]

        request(
            endpoint: "/api/cards/\(cardId)/comments",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: CommentListResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    func createComment(cardId: String, request: CreateCommentRequest, completion: @escaping (Result<CreateCommentResponse, NetworkError>) -> Void) {
        var parameters: Parameters = [
            "body": request.content,
            "visibility": request.visibility.rawValue
        ]
        if let parentCommentId = request.parentCommentId {
            parameters["parent_comment_id"] = parentCommentId
        }

        self.request(
            endpoint: "/api/cards/\(cardId)/comments",
            method: .post,
            parameters: parameters,
            responseType: CreateCommentResponse.self,
            suppressesPayloadLogging: true
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }
    func getUserProfile(actorId: String, completion: @escaping (Result<UserProfileResponse, NetworkError>) -> Void) {
        self.request(
            endpoint: "/api/v1/profile/\(actorId)",
            method: .get,
            encoding: URLEncoding.default,
            responseType: UserProfileResponse.self
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    func getCurrentUserProfile(completion: @escaping (Result<UserProfileResponse, NetworkError>) -> Void) {
        self.request(
            endpoint: "/api/v1/profile/me",
            method: .get,
            encoding: URLEncoding.default,
            responseType: UserProfileResponse.self
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    func getFavorites(page: Int, perPage: Int) async throws -> FavoritesListResponse {
        let read = request(
            endpoint: "/api/v1/actors/me/favorites",
            method: .get,
            parameters: ["per_page": perPage, "page": page],
            encoding: URLEncoding.default,
            responseType: FavoritesListResponse.self,
            presentsError: false,
            admission: captureSessionCheck()
        )
        guard let page = try await Self.firstValue(read) else { throw NetworkError.noData }
        return page
    }

    func deleteCard(cardId: String, completion: @escaping (Result<NetworkResponse<CardMessageData>, NetworkError>) -> Void) {
        deleteCard(id: cardId, presentsError: false)
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // MARK: 切换卡片置顶状态
    func toggleCardPin(cardId: String, completion: @escaping (Result<ToggleCardPinResponse, NetworkError>) -> Void) {
        self.request(
            endpoint: "/api/cards/\(cardId)/pin",
            method: .post,
            parameters: nil,
            encoding: URLEncoding.default,
            responseType: ToggleCardPinResponse.self
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // MARK: 取消卡片置顶状态
    func unpinCard(cardId: String, completion: @escaping (Result<ToggleCardPinResponse, NetworkError>) -> Void) {

        self.request(
            endpoint: "/api/cards/\(cardId)/pin",
            method: .delete,
            parameters: nil,
            encoding: URLEncoding.default,
            responseType: ToggleCardPinResponse.self
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // MARK: 获取回收站卡片列表
    func getTrashCards(page: Int = 1, perPage: Int = 20, completion: @escaping (Result<TrashListResponse, NetworkError>) -> Void) {
        let parameters: Parameters = [
            "per_page": perPage,
            "page": page
        ]

        self.request(
            endpoint: "/api/cards/trash",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: TrashListResponse.self
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // MARK: 恢复卡片
    func restoreCard(cardId: String, baseSyncToken: String? = nil, completion: @escaping (Result<NetworkResponse<CreateCardData>, NetworkError>) -> Void) {
        self.request(
            endpoint: "/api/cards/trash/\(cardId)/restore",
            method: .post,
            parameters: baseSyncToken.map { ["base_sync_token": $0] },
            headers: baseSyncToken.map { _ in HTTPHeaders(["Idempotency-Key": UUID().uuidString]) },
            responseType: NetworkResponse<CreateCardData>.self,
            presentsError: false
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // MARK: - Confirmed permanent deletion
    private struct PurgeResponse: Decodable {
        let success: Bool
        let data: NotePurgeWriteReceipt
    }

    /// The local NOTE transaction owns this frozen command until its matching
    /// receipt and local deletion commit together. This transport never clears it.
    func permanentlyDeleteNote(_ attempt: NotePurgeWriteAttempt) async throws -> NotePurgeWriteReceipt {
        try attempt.validate()
        let (token, generation) = try noteSyncCredentials(attempt.scope)
        guard let url = URL(string: baseURL + "/api/cards/trash/\(attempt.assetID)/permanent") else {
            throw NetworkError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(attempt.requestID, forHTTPHeaderField: "Idempotency-Key")
        request.httpBody = attempt.requestBody
        let response = await session.request(request).redirect(using: Redirector(behavior: .doNotFollow)).serializingData().response
        try checkNoteSyncSession(attempt.scope, token: token, generation: generation)
        guard let status = response.response?.statusCode else {
            throw NetworkError.networkError(response.error ?? AFError.explicitlyCancelled)
        }
        guard (200..<300).contains(status) else {
            let failure = response.data.flatMap { try? JSONDecoder().decode(LinkFailureEnvelope.self, from: $0).error }
            throw NetworkError.api(statusCode: status, code: failure?.reason ?? failure?.code, message: failure?.message)
        }
        guard response.error == nil, let bytes = response.value, bytes.count <= 16_384 else { throw NetworkError.noData }
        let value = try JSONDecoder().decode(PurgeResponse.self, from: bytes)
        guard value.success else { throw NoteLocalStoreError.invalidReceipt }
        try value.data.validate(for: attempt)
        return value.data
    }

    // MARK: 更新用户资料
    func updateUserProfilePublisher(
        username: String,
        bio: String,
        location: String,
        birthday: String
    ) -> AnyPublisher<UserProfileResponse, NetworkError> {
        var parameters: Parameters = [
            "username": username,
            "bio": bio,
            "city": location
        ]

        let trimmedBirthday = birthday.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBirthday.isEmpty {
            parameters["birthday"] = trimmedBirthday
        }

        return request(
            endpoint: "/api/v1/profile/me",
            method: .put,
            parameters: parameters,
            responseType: UserProfileResponse.self
        )
    }

    func updateUserProfile(
        username: String,
        bio: String,
        location: String,
        birthday: String,
        completion: @escaping (Result<UserProfileResponse, NetworkError>) -> Void
    ) {
        updateUserProfilePublisher(
            username: username,
            bio: bio,
            location: location,
            birthday: birthday
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // MARK: 搜索卡片
    func searchCards(query: String, page: Int = 1, perPage: Int = 20, completion: @escaping (Result<SearchResponse, NetworkError>) -> Void) {
        let parameters: Parameters = [
            "per_page": perPage,
            "page": page,
            "sort_order": "desc",
            "sort_by": "relevance",
            "search_type": "all",
            "query": query
        ]

        self.request(
            endpoint: "/api/v1/explore/search",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: SearchResponse.self
        )
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // MARK: 获取卡片详细信息
    func getCardDetailPublisher(
        cardId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<CardDetailResponse, NetworkError> {
        Deferred { [weak self] () -> AnyPublisher<CardDetailResponse, NetworkError> in
            let lifetime = DetailRequestLifetime()
            return Future<CardDetailResponse, NetworkError> { promise in
                Self.onMain {
                    guard let self else { promise(.failure(.unknown)); return }
                    guard !lifetime.isCancelled else { return }
                    let request = self.startRequest(
                        endpoint: "/api/cards/\(cardId)", method: .get,
                        encoding: URLEncoding.default,
                        responseType: CardDetailResponse.self, presentsError: presentsError,
                        acceptResult: { lifetime.finish() }, completion: { promise($0) }
                    )
                    lifetime.install(request)
                }
            }
            .handleEvents(receiveCancel: { [weak self] in
                if lifetime.cancel() {
                    DispatchQueue.main.async { self?.isLoading = false }
                }
            })
            .eraseToAnyPublisher()
        }.eraseToAnyPublisher()
    }

    func getCardDetail(cardId: String, presentsError: Bool = true, completion: @escaping (Result<CardDetailResponse, NetworkError>) -> Void) {
        getCardDetailPublisher(cardId: cardId, presentsError: presentsError)
        .sink(
            receiveCompletion: { completionResult in
                if case .failure(let error) = completionResult {
                    completion(.failure(error))
                }
            },
            receiveValue: { response in
                completion(.success(response))
            }
        )
        .store(in: &cancellables)
    }

    // Retrying an acknowledged-but-lost request must reproduce the body, including
    // nested source keys. Avoid a second encoding of an unordered dictionary.
    nonisolated static func mergeCommandEncoding(_ command: some Encodable) throws -> any ParameterEncoding {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return MergeRawJSONBodyEncoding(body: try encoder.encode(command))
    }

    func createMergeJob(_ request: MergeCardsRequest) -> AnyPublisher<MergeJobResponse, NetworkError> {
        do {
            return self.request(
                endpoint: "/api/merge/jobs",
                method: .post,
                encoding: try Self.mergeCommandEncoding(request),
                responseType: MergeJobResponse.self,
                presentsError: false
            )
        } catch {
            return Fail(error: NetworkError.encodingError).eraseToAnyPublisher()
        }
    }

    func getMergeJob(jobId: String) -> AnyPublisher<MergeJobResponse, NetworkError> {
        return self.request(
            endpoint: "/api/merge/jobs/\(jobId)",
            method: .get,
            encoding: URLEncoding.default,
            responseType: MergeJobResponse.self,
            presentsError: false
        )
    }

    func getMergeArtifact(jobId: String) -> AnyPublisher<MergeArtifactResponse, NetworkError> {
        requestData(
            endpoint: "/api/merge/jobs/\(jobId)/artifact",
            method: .get,
            encoding: URLEncoding.default,
            accept: "application/json",
            presentsError: false
        )
        .tryMap { try MergeArtifactResponse.decode(responseData: $0) }
        .mapError { error in
            (error as? NetworkError) ?? .decodingError
        }
        .eraseToAnyPublisher()
    }

    // Called by the nonisolated async Merge service before entering MainActor.
    // Body construction copies the original document bytes before request creation.
    nonisolated static func mergeArtifactEncoding(_ request: MergeArtifactSaveRequestDTO) throws -> any ParameterEncoding {
        do {
            return MergeRawJSONBodyEncoding(body: try request.canonicalBody())
        } catch {
            throw NetworkError.encodingError
        }
    }

    func reviseMergeMainImage(jobID: String, actorID: String,
                              input: MergeMainImageRequest) -> AnyPublisher<MergeMainImageResponseDTO, NetworkError> {
        let generation = AuthManager.shared.sessionGeneration
        do {
            return request(endpoint: "/api/merge/jobs/\(jobID)/artifact/main-image", method: .post,
                parameters: try encodedParameters(input), responseType: MergeMainImageResponseDTO.self,
                presentsError: false, suppressesPayloadLogging: true, admission: {
                    let auth = AuthManager.shared
                    return auth.canEnterProduct && auth.currentUser?.id == actorID && auth.sessionGeneration == generation
                })
        } catch {
            return Fail(error: NetworkError.encodingError).eraseToAnyPublisher()
        }
    }

    func saveMergeArtifact(
        jobID: String,
        encoding: any ParameterEncoding
    ) -> AnyPublisher<MergeArtifactSaveResponse, NetworkError> {
        request(
            endpoint: "/api/merge/jobs/\(jobID)/artifact",
            method: .put,
            parameters: [:],
            encoding: encoding,
            responseType: MergeArtifactSaveResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true
        )
    }

    func cancelMergeJob(
        jobId: String,
        request: CancelMergeJobRequest
    ) -> AnyPublisher<MergeJobResponse, NetworkError> {
        do {
            return self.request(
                endpoint: "/api/merge/jobs/\(jobId)/cancel",
                method: .post,
                encoding: try Self.mergeCommandEncoding(request),
                responseType: MergeJobResponse.self,
                presentsError: false
            )
        } catch {
            return Fail(error: NetworkError.encodingError)
                .eraseToAnyPublisher()
        }
    }

    func listMergeCapabilities() -> AnyPublisher<MergeCapabilitiesResponse, NetworkError> {
        self.request(
            endpoint: "/api/merge/capabilities",
            method: .get,
            encoding: URLEncoding.default,
            responseType: MergeCapabilitiesResponse.self,
            presentsError: false
        )
    }

    func getSharePreview(
        cardId: String
    ) -> AnyPublisher<SharePreviewWireResponse, NetworkError> {
        request(
            endpoint: "/api/cards/\(cardId)/share-preview",
            parameters: ["template": "auto"],
            encoding: URLEncoding.default,
            responseType: SharePreviewWireResponse.self,
            presentsError: false
        )
    }

    func getShareArtifactImage(
        cardId: String,
        artifactId: String
    ) -> AnyPublisher<Data, NetworkError> {
        requestData(
            endpoint: "/api/cards/\(cardId)/share-artifacts/\(artifactId)/image",
            accept: "image/png",
            presentsError: false
        )
    }

    func pinShareArtifact(
        cardId: String,
        artifactId: String
    ) -> AnyPublisher<SharePinWireResponse, NetworkError> {
        request(
            endpoint: "/api/cards/\(cardId)/share-artifacts/\(artifactId)/pin",
            method: .post,
            responseType: SharePinWireResponse.self,
            presentsError: false
        )
    }

    func createContentReport(
        _ input: ContentReportWireRequest
    ) -> AnyPublisher<ContentReportWireEnvelope, NetworkError> {
        do {
            return request(
                endpoint: "/api/content-reports",
                method: .post,
                parameters: try encodedParameters(input),
                responseType: ContentReportWireEnvelope.self,
                presentsError: false
            )
        } catch {
            return Fail(error: .encodingError).eraseToAnyPublisher()
        }
    }

    // MARK: 关注相关API

    private func retireFollowStatus(_ authorID: String) {
        guard let read = followReads.invalidate(authorID) else { return }
        read.cancel()
        finishCancelledRead()
    }

    /// 关注用户
    func followUser(
        targetActorId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<FollowResponse, NetworkError> {
        let session = readSession
        return self.request(
            endpoint: "/api/follows/\(targetActorId)",
            method: .post,
            responseType: FollowResponse.self,
            presentsError: presentsError,
            onSuccess: { [weak self] in if $0.success { self?.retireFollowStatus(targetActorId) } },
            admission: { [weak self] in self?.readSession == session }
        )
    }

    /// 取消关注用户
    func unfollowUser(
        targetActorId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<UnfollowResponse, NetworkError> {
        let session = readSession
        return self.request(
            endpoint: "/api/follows/\(targetActorId)",
            method: .delete,
            responseType: UnfollowResponse.self,
            presentsError: presentsError,
            onSuccess: { [weak self] in if $0.success { self?.retireFollowStatus(targetActorId) } },
            admission: { [weak self] in self?.readSession == session }
        )
    }

    /// 检查关注状态
    func checkFollowStatus(targetActorIds: [String]) -> AnyPublisher<FollowStatusResponse, NetworkError> {
        guard let targetActorId = targetActorIds.first, targetActorIds.count == 1 else {
            return Fail(error: NetworkError.serverError(400, "Go profile API supports one follow-status target per request")).eraseToAnyPublisher()
        }

        return sharedRead(followReads, id: targetActorId, endpoint: "/api/v1/profile/\(targetActorId)")
        .map { response in
            FollowStatusResponse(
                success: response.success,
                message: response.message ?? "",
                data: [targetActorId: response.data.isFollowing ?? false]
            )
        }
        .eraseToAnyPublisher()
    }

    /// 拉黑用户
    func blockUser(
        blockedActorId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<BlockUserResponse, NetworkError> {
        let readSession = AuthManager.shared.cardReadSession
        return self.request(
            endpoint: "/api/user-blocks/\(blockedActorId)",
            method: .post,
            responseType: BlockUserResponse.self,
            presentsError: presentsError
        )
        .receive(on: DispatchQueue.main)
        .handleEvents(receiveOutput: { response in
            guard response.success, let readSession, AuthManager.shared.cardReadSession == readSession else { return }
            // Explore cards do not carry a reliable owner ID for selective eviction.
            NotificationCenter.default.post(name: .cardReadSessionDidChange, object: nil)
        })
        .eraseToAnyPublisher()
    }

    /// 取消拉黑用户
    func unblockUser(
        blockedActorId: String,
        presentsError: Bool = true
    ) -> AnyPublisher<UnblockUserResponse, NetworkError> {
        return self.request(
            endpoint: "/api/user-blocks/\(blockedActorId)",
            method: .delete,
            responseType: UnblockUserResponse.self,
            presentsError: presentsError
        )
    }

    func getBlockedActors(
        cursor: String? = nil,
        limit: Int = 20,
        presentsError: Bool = true
    ) -> AnyPublisher<BlockedActorsResponse, NetworkError> {
        var parameters: Parameters = ["limit": limit]
        if let cursor, !cursor.isEmpty {
            parameters["cursor"] = cursor
        }
        return self.request(
            endpoint: "/api/user-blocks",
            method: .get,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: BlockedActorsResponse.self,
            presentsError: presentsError
        )
    }

    // MARK: Apple登录API

    /// Apple登录
    func appleLogin(loginRequest: AppleLoginRequest) -> AnyPublisher<AuthResponse, NetworkError> {
        var parameters: Parameters = [
            "identity_token": loginRequest.identityToken
        ]
        if !loginRequest.authorizationCode.isEmpty {
            parameters["authorization_code"] = loginRequest.authorizationCode
        }
        let fullName = [loginRequest.userInfo.name.firstName, loginRequest.userInfo.name.lastName]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !fullName.isEmpty {
            parameters["full_name"] = fullName
        }
        Self.appendAccessPair(
            code: loginRequest.accessCode,
            key: loginRequest.idempotencyKey,
            to: &parameters
        )

        return self.request(
            endpoint: "/api/auth/apple-login",
            method: .post,
            parameters: parameters,
            responseType: AuthResponse.self,
            presentsError: false,
            suppressesPayloadLogging: true,
            isCredentialExchange: true
        )
    }

    // MARK: - 卡片链接API

    private struct ChangedLinkSnapshot: Error {}

    /// 获取卡片链接
    func getCardLinks(cardId: String, requiringNewRead: Bool = false) -> AnyPublisher<CardLinksResponse, NetworkError> {
        let session = readSession
        let old = requiringNewRead ? linkReads.invalidate(cardId) : nil
        let read = sharedRead(linkReads, id: cardId, endpoint: "/api/cards/\(cardId)/links", parameters: ["include": "cards"])
        old?.cancel(.networkError(ChangedLinkSnapshot()))
        // An active editor still needs unrelated links. Rejoin the post-write GET
        // only for a confirmed mutation or explicit refresh, never for access loss.
        return read.catch { [weak self] error -> AnyPublisher<CardLinksResponse, NetworkError> in
            guard case .networkError(is ChangedLinkSnapshot) = error,
                  let self, self.readSession == session else { return Fail(error: error).eraseToAnyPublisher() }
            return self.getCardLinks(cardId: cardId)
        }.eraseToAnyPublisher()
    }

    func commitMergeJob(
        jobId: String,
        request: CommitMergeJobRequest
    ) -> AnyPublisher<MergeCommitResponse, NetworkError> {
        do {
            return self.request(
                endpoint: "/api/merge/jobs/\(jobId)/commit",
                method: .post,
                encoding: try Self.mergeCommandEncoding(request),
                responseType: MergeCommitResponse.self,
                presentsError: false
            )
        } catch {
            return Fail(error: NetworkError.encodingError).eraseToAnyPublisher()
        }
    }

    func getOnboardingStatus(
    ) -> AnyPublisher<NetworkResponse<OnboardingStatusSnapshot>, NetworkError> {
        request(
            endpoint: "/api/v1/onboarding/status",
            responseType: NetworkResponse<OnboardingStatusSnapshot>.self,
            presentsError: false
        )
    }

    func startOnboarding(
        flowVersion: Int
    ) -> AnyPublisher<NetworkResponse<OnboardingGuideSession>, NetworkError> {
        request(
            endpoint: "/api/v1/onboarding/sessions",
            method: .post,
            parameters: ["flow_version": flowVersion],
            responseType: NetworkResponse<OnboardingGuideSession>.self,
            presentsError: false
        )
    }

    func getCurrentOnboarding(
    ) -> AnyPublisher<NetworkResponse<OnboardingGuideSession>, NetworkError> {
        request(
            endpoint: "/api/v1/onboarding/sessions/current",
            responseType: NetworkResponse<OnboardingGuideSession>.self,
            presentsError: false
        )
    }

    func respondToOnboarding(
        sessionID: String,
        expectedState: String,
        input: OnboardingGuideInput
    ) -> AnyPublisher<NetworkResponse<OnboardingGuideSession>, NetworkError> {
        do {
            var parameters = try encodedParameters(input)
            parameters["expected_state"] = expectedState
            return request(
                endpoint: "/api/v1/onboarding/sessions/\(sessionID)/respond",
                method: .post,
                parameters: parameters,
                responseType: NetworkResponse<OnboardingGuideSession>.self,
                presentsError: false
            )
        } catch {
            return Fail(error: NetworkError.encodingError).eraseToAnyPublisher()
        }
    }

    func completeOnboarding(
        sessionID: String
    ) -> AnyPublisher<NetworkResponse<OnboardingGuideSession>, NetworkError> {
        request(
            endpoint: "/api/v1/onboarding/sessions/\(sessionID)/complete",
            method: .post,
            responseType: NetworkResponse<OnboardingGuideSession>.self,
            presentsError: false
        )
    }

    func skipOnboarding(
        sessionID: String
    ) -> AnyPublisher<NetworkResponse<OnboardingGuideSession>, NetworkError> {
        request(
            endpoint: "/api/v1/onboarding/sessions/\(sessionID)/skip",
            method: .post,
            responseType: NetworkResponse<OnboardingGuideSession>.self,
            presentsError: false
        )
    }



}

// MARK: - Chora profile, note import, and Notion source APIs
extension NetworkManager {
    func getChoraAgentProfile() -> AnyPublisher<ChoraDataEnvelope<ChoraAgentProfileResponse>, NetworkError> {
        let spec = ChoraSourceRequests.agentProfile
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: ChoraDataEnvelope<ChoraAgentProfileResponse>.self,
            presentsError: spec.presentsError
        )
    }

    func getChoraAgentUsers() -> AnyPublisher<ChoraDataEnvelope<ChoraAgentUsersResponse>, NetworkError> {
        let spec = ChoraSourceRequests.agentUsers
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: ChoraDataEnvelope<ChoraAgentUsersResponse>.self,
            presentsError: spec.presentsError
        )
    }

    func getChoraOwnProfile() -> AnyPublisher<ChoraDataEnvelope<ChoraOwnProfileResponse>, NetworkError> {
        let spec = ChoraSourceRequests.ownProfile
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: ChoraDataEnvelope<ChoraOwnProfileResponse>.self,
            presentsError: spec.presentsError
        )
    }

    func getChoraGrowth(
        agentActorID: String
    ) -> AnyPublisher<ChoraGrowthViewEnvelope, NetworkError> {
        let spec = ChoraSourceRequests.growth
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            parameters: [spec.queryFields[0]: agentActorID],
            encoding: URLEncoding.default,
            responseType: ChoraGrowthViewEnvelope.self,
            presentsError: spec.presentsError
        )
    }

    func updateChoraAgentDisplayName(
        agentActorID: String,
        displayName: String
    ) -> AnyPublisher<ChoraDataEnvelope<ChoraAgentUserResponse>, NetworkError> {
        let spec = ChoraSourceRequests.agentDisplayName(agentActorID)
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            parameters: [spec.bodyFields[0]: displayName],
            responseType: ChoraDataEnvelope<ChoraAgentUserResponse>.self,
            presentsError: spec.presentsError
        )
    }

    func updateChoraPreferredAddress(
        _ value: String
    ) -> AnyPublisher<ChoraDataEnvelope<ChoraOwnProfileResponse>, NetworkError> {
        let spec = ChoraSourceRequests.preferredAddress
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            parameters: [spec.bodyFields[0]: value],
            responseType: ChoraDataEnvelope<ChoraOwnProfileResponse>.self,
            presentsError: spec.presentsError
        )
    }

    func updateChoraAgentAvatar(
        agentActorID: String,
        data: Data,
        filename: String,
        mimeType: String
    ) -> AnyPublisher<ChoraDataEnvelope<ChoraOwnProfileResponse>, NetworkError> {
        let spec = ChoraSourceRequests.agentAvatar
        return multipartRequest(
            spec: spec,
            responseType: ChoraDataEnvelope<ChoraOwnProfileResponse>.self
        ) { form in
            form.append(
                Data(agentActorID.utf8),
                withName: spec.multipartFields[0]
            )
            form.append(
                data,
                withName: spec.multipartFields[1],
                fileName: filename,
                mimeType: mimeType
            )
        }
    }

    func enqueueNoteImport(
        parts: [NoteImportUploadPart],
        clientRequestID: String,
        termination: NoteImportUploadTermination
    ) -> AnyPublisher<NoteImportUploadTransportResult, NetworkError> {
        let spec = ChoraSourceRequests.noteImportEnqueue
        return multipartDataRequest(
            spec: spec,
            termination: termination
        ) { form in
            for part in parts {
                form.append(
                    part.url,
                    withName: spec.multipartFields[0],
                    fileName: part.filename,
                    mimeType: part.mimeType
                )
                form.append(
                    Data(part.sourceKey.utf8),
                    withName: spec.multipartFields[1]
                )
                form.append(
                    Data(part.label.utf8),
                    withName: spec.multipartFields[2]
                )
            }
            form.append(
                Data(clientRequestID.utf8),
                withName: spec.multipartFields[3]
            )
        }
        .map { payload in
            if let response = try? JSONDecoder().decode(
                NoteImportEnqueueResponse.self,
                from: payload.data
            ) {
                return .response(response)
            }
            return .undecodableSuccess(statusCode: payload.statusCode)
        }
        .eraseToAnyPublisher()
    }

    func getNoteImportJobs(
        limit: Int
    ) -> AnyPublisher<NoteImportJobListResponse, NetworkError> {
        let spec = ChoraSourceRequests.noteImportList
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            parameters: [spec.queryFields[0]: limit],
            encoding: URLEncoding.default,
            responseType: NoteImportJobListResponse.self,
            presentsError: spec.presentsError
        )
    }

    func getNoteImportJob(
        id: String
    ) -> AnyPublisher<NoteImportJobDetailResponse, NetworkError> {
        let spec = ChoraSourceRequests.noteImportDetail(id)
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: NoteImportJobDetailResponse.self,
            presentsError: spec.presentsError
        )
    }

    func cancelNoteImportJob(
        id: String
    ) -> AnyPublisher<NoteImportCancelResponse, NetworkError> {
        let spec = ChoraSourceRequests.noteImportCancel(id)
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: NoteImportCancelResponse.self,
            presentsError: spec.presentsError
        )
    }

    func getNotionStatus() -> AnyPublisher<NotionStatusResponse, NetworkError> {
        let spec = ChoraSourceRequests.notionStatus
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: NotionStatusResponse.self,
            presentsError: spec.presentsError
        )
    }

    func getNotionAuthorizationURL() -> AnyPublisher<NotionConnectResponse, NetworkError> {
        let spec = ChoraSourceRequests.notionConnect
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            parameters: spec.queryValues,
            encoding: URLEncoding.default,
            responseType: NotionConnectResponse.self,
            presentsError: spec.presentsError
        )
    }

    func getNotionPages(
        query: String?
    ) -> AnyPublisher<NotionPagesResponse, NetworkError> {
        let spec = ChoraSourceRequests.notionPages
        var parameters: Parameters?
        if let query {
            parameters = [spec.queryFields[0]: query]
        }
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            parameters: parameters,
            encoding: URLEncoding.default,
            responseType: NotionPagesResponse.self,
            presentsError: spec.presentsError
        )
    }

    func enqueueNotionImport(
        pageIDs: [String]
    ) -> AnyPublisher<NotionEnqueueResponse, NetworkError> {
        let spec = ChoraSourceRequests.notionEnqueue
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            parameters: [spec.bodyFields[0]: pageIDs],
            responseType: NotionEnqueueResponse.self,
            presentsError: spec.presentsError
        )
    }

    func getNotionImportJob(
        id: String
    ) -> AnyPublisher<NotionImportJobResponse, NetworkError> {
        let spec = ChoraSourceRequests.notionJob(id)
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: NotionImportJobResponse.self,
            presentsError: spec.presentsError
        )
    }

    func disconnectNotion() -> AnyPublisher<NotionDisconnectResponse, NetworkError> {
        let spec = ChoraSourceRequests.notionDisconnect
        return request(
            endpoint: spec.endpoint,
            method: spec.httpMethod,
            responseType: NotionDisconnectResponse.self,
            presentsError: spec.presentsError
        )
    }

    private struct MultipartPayload {
        let data: Data
        let statusCode: Int
    }

    private func multipartRequest<Response: Decodable>(
        spec: ChoraSourceRequestSpec,
        responseType: Response.Type,
        form: @escaping (MultipartFormData) -> Void
    ) -> AnyPublisher<Response, NetworkError> {
        let termination = NoteImportUploadTermination()
        return multipartDataRequest(
            spec: spec,
            termination: termination,
            form: form
        )
        .tryMap { payload in
            do {
                return try JSONDecoder().decode(responseType, from: payload.data)
            } catch {
                throw NetworkError.decodingError
            }
        }
        .mapError { ($0 as? NetworkError) ?? .unknown }
        .eraseToAnyPublisher()
    }

    private func multipartDataRequest(
        spec: ChoraSourceRequestSpec,
        termination: NoteImportUploadTermination,
        form: @escaping (MultipartFormData) -> Void
    ) -> AnyPublisher<MultipartPayload, NetworkError> {
        Deferred { [weak self] () -> AnyPublisher<MultipartPayload, NetworkError> in
            guard let self else {
                termination.signal()
                return Fail(error: .unknown).eraseToAnyPublisher()
            }
            var headers = self.authorizedHeaders()
            headers.remove(name: "Content-Type")
            let request = self.session.upload(
                multipartFormData: form,
                to: "\(self.baseURL)\(spec.endpoint)",
                usingThreshold: spec.multipartEncodingThreshold
                    ?? MultipartFormData.encodingMemoryThreshold,
                method: spec.httpMethod,
                headers: headers
            )
            .validate()
            let upstream = request.publishData()
                .tryMap { response -> MultipartPayload in
                    switch response.result {
                    case .success(let data):
                        return MultipartPayload(
                            data: data,
                            statusCode: response.response?.statusCode ?? 200
                        )
                    case .failure(let error):
                        if spec.presentsError,
                           let data = response.data,
                           let message = self.extractMessage(from: data),
                           !message.isEmpty {
                            self.presentErrorAlert(message: message)
                        }
                        throw self.handleError(
                            error,
                            response: response.response
                        )
                    }
                }
                .mapError { ($0 as? NetworkError) ?? .unknown }
                .eraseToAnyPublisher()
            return MultipartUploadPublisherBuilder.publisher(
                handle: AlamofireMultipartUploadHandle(request: request),
                upstream: upstream,
                termination: termination
            )
        }
        .eraseToAnyPublisher()
    }
}

private final class AlamofireMultipartUploadHandle:
    MultipartUploadHandling,
    Sendable
{
    private let request: UploadRequest

    init(request: UploadRequest) {
        self.request = request
    }

    func cancel() {
        request.cancel()
    }

    func observeTermination(
        _ callback: @escaping @Sendable () -> Void
    ) {
        request.responseData { _ in callback() }
    }
}

private extension ChoraSourceRequestSpec {
    var httpMethod: HTTPMethod { HTTPMethod(rawValue: method.rawValue) }
}

struct CardLinksResponse: Codable {
    let success: Bool
    let message: String?
    let data: CardLinksData
}

struct DeleteLinkData: Codable {
    let removed: Bool
    let sourceAssetId: String
    let targetAssetId: String
    let noteLinkID: String
    let clientRequestID: String
    let activityId: String
    let actionLogId: String

    enum CodingKeys: String, CodingKey {
        case removed
        case sourceAssetId = "source_asset_id"
        case targetAssetId = "target_asset_id"
        case noteLinkID = "note_link_id"
        case clientRequestID = "client_request_id"
        case activityId = "activity_id"
        case actionLogId = "action_log_id"
    }
}

// MARK: - Scoped note synchronization
extension NetworkManager {
    @MainActor
    func noteSyncRequest(scope: NoteStoreScope, path: String, method: NoteSyncHTTPMethod,
                         body: Data? = nil, operationID: String? = nil) async throws -> Data {
        let response = try await scopedNoteResponse(scope: scope, path: path, method: method, body: body, operationID: operationID)
        return try noteSyncData(response)
    }

    @MainActor
    func notePrivacyRequest(scope: NoteStoreScope, assetID: String, command: NotePrivacyCommand? = nil) async throws -> NotePrivacyPolicy {
        guard NotePrivacyWire.validID(assetID), command == nil || (command?.assetID == assetID && command?.scope == scope)
        else { throw NotePrivacyError.invalidCommand }
        let path = APIEnvironment.visibilityPath(assetID: assetID)
        guard command == nil || command?.path == path else { throw NotePrivacyError.invalidCommand }
        let response = try await scopedNoteResponse(scope: scope, path: command?.path ?? path,
            method: command == nil ? .get : .post, body: command?.bytes, operationID: command?.requestID.uuidString)
        guard let status = response.response?.statusCode, let data = response.data, response.error == nil else {
            throw NotePrivacyError.outcomeUnknown
        }
        return try NotePrivacyWire.decode(status: status, data: data, assetID: assetID, command: command)
    }

    @MainActor
    private func scopedNoteResponse(scope: NoteStoreScope, path: String, method: NoteSyncHTTPMethod,
                                    body: Data?, operationID: String?, backgroundRevision: Int64? = nil) async throws -> AFDataResponse<Data> {
        let (token, generation) = try noteSyncCredentials(scope)
        guard path.hasPrefix("/api/"), let url = URL(string: baseURL + path) else { throw NoteSyncFailure.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let operationID { request.setValue(operationID, forHTTPHeaderField: "Idempotency-Key") }
        if let backgroundRevision { request.setValue("\"" + String(backgroundRevision) + "\"", forHTTPHeaderField: "If-Match") }
        let response = await session.request(request).redirect(using: Redirector(behavior: .doNotFollow))
            .serializingData().response
        try checkNoteSyncSession(scope, token: token, generation: generation)
        return response
    }

    @MainActor
    func noteSyncUpload(scope: NoteStoreScope, attachment: NoteLocalAttachment, data: Data) async throws -> Data {
        let response = try await scopedMediaUpload(scope: scope, attachment: attachment, data: data, kind: "inline")
        return try noteSyncData(response)
    }

    @MainActor
    private func scopedMediaUpload(scope: NoteStoreScope, attachment: NoteLocalAttachment, data: Data, kind: String) async throws -> AFDataResponse<Data> {
        let (token, generation) = try noteSyncCredentials(scope)
        guard !data.isEmpty, data.count == attachment.byteCount, data.count <= 25 * 1024 * 1024 else {
            throw NoteSyncFailure.validation
        }
        let headers: HTTPHeaders = [.authorization(bearerToken: token), .accept("application/json"),
            HTTPHeader(name: "Idempotency-Key", value: attachment.uploadID)]
        let response = await session.upload(multipartFormData: { form in
            form.append(data, withName: "file", fileName: attachment.originalFilename, mimeType: attachment.mimeType)
            form.append(Data(kind.utf8), withName: "kind")
        }, to: baseURL + APIEnvironment.noteMediaUploadPath, method: .post, headers: headers)
            .redirect(using: Redirector(behavior: .doNotFollow)).serializingData().response
        try checkNoteSyncSession(scope, token: token, generation: generation)
        return response
    }

    @MainActor
    func noteSyncDownload(scope: NoteStoreScope, url: URL) async throws -> Data {
        let (token, generation) = try noteSyncCredentials(scope)
        var request = URLRequest(url: url)
        // Signed object URLs can have another origin. Never give that origin an API bearer token.
        if let origin = URL(string: baseURL), url.scheme == origin.scheme,
           url.host == origin.host, url.port == origin.port {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        let response = await session.request(request).redirect(using: Redirector(behavior: .doNotFollow))
            .serializingData().response
        try checkNoteSyncSession(scope, token: token, generation: generation)
        return try noteSyncData(response)
    }

    @MainActor
    private func noteSyncCredentials(_ scope: NoteStoreScope) throws -> (String, UInt64) {
        let auth = AuthManager.shared
        guard scope.environmentID == baseURL, scope.actorID == auth.currentUser?.id,
              auth.canEnterProduct, let token = authToken, !token.isEmpty else {
            throw NoteSyncFailure.authenticationRequired
        }
        return (token, auth.sessionGeneration)
    }

    @MainActor
    private func checkNoteSyncSession(_ scope: NoteStoreScope, token: String, generation: UInt64) throws {
        try Task.checkCancellation()
        let auth = AuthManager.shared
        guard auth.sessionGeneration == generation, authToken == token,
              scope.actorID == auth.currentUser?.id, scope.environmentID == baseURL,
              auth.canEnterProduct else { throw CancellationError() }
    }

    private func noteSyncData(_ response: AFDataResponse<Data>) throws -> Data {
        guard let http = response.response else { throw NoteSyncFailure.transient(retryAfter: nil) }
        guard (200..<300).contains(http.statusCode) else {
            throw NoteSyncHTTP.failure(status: http.statusCode, body: response.data ?? Data(),
                retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        guard response.error == nil, let data = response.value else { throw NoteSyncFailure.transient(retryAfter: nil) }
        return data
    }
}

@MainActor
protocol NoteBackgroundTransport {
    func backgroundObservation(scope: NoteStoreScope, asset: String) async throws -> NoteBackgroundObservation
    func uploadBackground(_ command: NoteBackgroundCommand, bytes: Data) async throws -> String
    func writeBackground(_ command: NoteBackgroundCommand) async throws -> NoteBackgroundObservation
}

extension NetworkManager: NoteBackgroundTransport {
    @MainActor
    func backgroundObservation(scope: NoteStoreScope, asset: String) async throws -> NoteBackgroundObservation {
        guard NotePrivacyWire.validID(asset) else { throw NoteBackgroundError.changed }
        let r = try await scopedNoteResponse(scope: scope, path: APIEnvironment.noteCardPath(asset), method: .get, body: nil, operationID: nil)
        guard r.error == nil, let status = r.response?.statusCode, let data = r.data else { throw NoteBackgroundError.unknown }
        return try await Task.detached { try NoteBackgroundWire.observation(status: status, data: data, scope: scope, asset: asset, contentPath: APIEnvironment.mediaContentPath) }.value
    }

    @MainActor
    func uploadBackground(_ command: NoteBackgroundCommand, bytes: Data) async throws -> String {
        guard let image = command.image else { throw NoteBackgroundError.changed }
        let r = try await scopedMediaUpload(scope: command.scope, attachment: image, data: bytes, kind: "background")
        guard r.error == nil, let status = r.response?.statusCode, let data = r.data else { throw NoteBackgroundError.unknown }
        return try NoteBackgroundWire.upload(status: status, data: data, command: command, contentPath: APIEnvironment.mediaContentPath)
    }

    @MainActor
    func writeBackground(_ command: NoteBackgroundCommand) async throws -> NoteBackgroundObservation {
        guard let asset = command.assetID, NotePrivacyWire.validID(asset), (command.logicalRef != nil) == (command.image != nil) else {
            throw NoteBackgroundError.changed
        }
        let body = try command.logicalRef.map { try JSONEncoder().encode(["background_media_ref": $0]) }
        let r = try await scopedNoteResponse(scope: command.scope, path: APIEnvironment.noteBackgroundPath(asset),
            method: body == nil ? .delete : .patch, body: body, operationID: nil, backgroundRevision: command.baseline)
        guard r.error == nil, let status = r.response?.statusCode, let data = r.data else { throw NoteBackgroundError.unknown }
        let current = try await Task.detached {
            try NoteBackgroundWire.observation(status: status, data: data, scope: command.scope, asset: asset, contentPath: APIEnvironment.mediaContentPath)
        }.value
        guard current.revision == command.baseline + 1,
              current.displayRef == command.logicalRef.map({ APIEnvironment.mediaContentPath($0) + "?asset_id=" + asset }) else {
            throw NoteBackgroundError.unknown
        }
        return current
    }
}
