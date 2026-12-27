import Foundation

/// The app's only connection out (#295, ADR 0016). It is made only when the person has turned
/// exchange rates on. It downloads one public file, the same for everyone, so the request says
/// nothing about the ledger, not even which currencies are in it.
enum ExchangeRateFeed {
  static let address = "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml"

  static func download() async throws -> Data {
    guard let url = URL(string: address) else { throw URLError(.badURL) }
    // Nothing is kept between downloads: no cookies, no cache, no stored sign-ins.
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCache = nil
    configuration.timeoutIntervalForResource = 30
    var request = URLRequest(url: url)
    // Instead of the app's name and version, which macOS would send by itself.
    request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    let (data, response) = try await session.data(for: request, delegate: NoRedirects())
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw URLError(.badServerResponse)
    }
    return data
  }

  /// The file has one address. Being sent elsewhere means something is wrong.
  private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? { nil }
  }
}
