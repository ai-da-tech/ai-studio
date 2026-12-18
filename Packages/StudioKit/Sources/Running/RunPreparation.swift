/// Deliver a prepared launch only if Stop or a newer run hasn't cancelled it.
/// Some preparation steps finish normally even after their caller cancels them.
public enum RunPreparation {
    @MainActor
    public static func start<Value>(
        _ prepare: @escaping @MainActor () async throws -> Value,
        completion: @escaping @MainActor (Result<Value, Error>) -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            guard !Task.isCancelled else { return }
            let result: Result<Value, Error>
            do { result = .success(try await prepare()) }
            catch { result = .failure(error) }
            guard !Task.isCancelled else { return }
            completion(result)
        }
    }
}
