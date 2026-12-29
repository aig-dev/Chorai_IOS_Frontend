import Combine
import CoreFlow
import Foundation

struct NetworkCoreInterestSelectionService: CoreInterestSelectionServing,
    Sendable {
    private let network: NetworkManager
    private let isCurrentSession: @MainActor @Sendable () -> Bool

    @MainActor
    init(network: NetworkManager = .shared) {
        self.network = network
        self.isCurrentSession = network.captureSessionCheck()
    }

    func fetchOptions() async throws -> [String] {
        let response = try await firstValue(
            from: network.getInterests(presentsError: false, admission: isCurrentSession)
        )
        guard response.success else {
            throw InterestSelectionError.transport(code: "options_rejected")
        }
        return response.data.map(\.id)
    }

    func fetchSelection() async throws -> [String] {
        let response = try await firstValue(
            from: network.getUserInterests(presentsError: false, admission: isCurrentSession)
        )
        guard response.success else {
            throw InterestSelectionError.transport(code: "selection_rejected")
        }
        return response.data.domains
    }

    func save(domains: [String]) async throws -> [String] {
        guard !domains.isEmpty else { throw InterestSelectionError.transport(code: "empty_selection") }
        let response = try await firstValue(
            from: network.saveUserInterests(
                request: SaveUserInterestsRequest(domains: domains),
                presentsError: false, admission: isCurrentSession
            )
        )
        guard response.success, response.data.interestSelectionCompleted != false else {
            throw InterestSelectionError.transport(code: "save_rejected")
        }
        return response.data.domains
    }

    @MainActor
    private func firstValue<T: Sendable>(
        from publisher: @autoclosure @MainActor @Sendable () -> AnyPublisher<T, NetworkError>
    ) async throws -> T {
        try Task.checkCancellation()
        do {
            guard let value = try await NetworkManager.firstValue(publisher()) else {
                throw InterestSelectionError.transport(code: "empty_response")
            }
            return value
        } catch let error as InterestSelectionError {
            throw error
        } catch let error as NetworkError {
            throw InterestSelectionError.transport(code: error.interestCode)
        } catch {
            throw InterestSelectionError.transport(code: "unknown")
        }
    }
}

private extension NetworkError {
    var interestCode: String {
        switch self {
        case .invalidURL: "invalid_url"
        case .noData: "no_data"
        case .decodingError: "decoding"
        case .encodingError: "encoding"
        case .serverError(let status, _): "server_\(status)"
        case .api(let status, let code, _, _): code ?? "api_\(status)"
        case .networkError: "network"
        case .unauthorized: "unauthorized"
        case .forbidden: "forbidden"
        case .notFound: "not_found"
        case .timeout: "timeout"
        case .unknown: "unknown"
        }
    }
}
