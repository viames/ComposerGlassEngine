import CryptoKit
import Foundation

public struct ComposerHTTPResponse: Sendable {
  public let data: Data
  public let statusCode: Int
  public let headers: [String: String]
  public let finalURL: URL

  public init(
    data: Data,
    statusCode: Int,
    headers: [String: String] = [:],
    finalURL: URL
  ) {
    self.data = data
    self.statusCode = statusCode
    self.headers = headers.reduce(into: [:]) { result, item in
      result[item.key.lowercased()] = item.value
    }
    self.finalURL = finalURL
  }

  public func header(named name: String) -> String? {
    headers[name.lowercased()]
  }
}

public protocol ComposerRepositoryTransport: Sendable {
  func response(for request: URLRequest) async throws -> ComposerHTTPResponse
}

public struct URLSessionComposerRepositoryTransport: ComposerRepositoryTransport {
  private let session: URLSession
  private static let redirectPolicy = ComposerRepositoryRedirectPolicy()

  public init(session: URLSession = URLSession(configuration: .ephemeral)) {
    self.session = session
  }

  public func response(for request: URLRequest) async throws -> ComposerHTTPResponse {
    let (data, response) = try await session.data(for: request, delegate: Self.redirectPolicy)
    guard let response = response as? HTTPURLResponse, let finalURL = response.url else {
      throw ComposerRepositoryError.invalidResponse
    }
    let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, item in
      guard let name = item.key as? String else {
        return
      }
      result[name] = String(describing: item.value)
    }
    return ComposerHTTPResponse(
      data: data,
      statusCode: response.statusCode,
      headers: headers,
      finalURL: finalURL
    )
  }
}

private final class ComposerRepositoryRedirectPolicy: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? {
    guard let target = request.url, let source = response.url,
      target.scheme == "https", target.user == nil, target.password == nil
    else { return nil }
    guard source.host != target.host || (source.port ?? 443) != (target.port ?? 443) else {
      return request
    }
    guard task.originalRequest?.httpMethod == "GET" else { return nil }
    var redirected = request
    for header in ["Authorization", "Proxy-Authorization", "Cookie"] {
      redirected.setValue(nil, forHTTPHeaderField: header)
    }
    return redirected
  }
}

public actor ComposerRepositoryClient {
  private struct CachedDocument: Codable, Sendable {
    let data: Data
    let lastModified: String?
    let storedAt: Date
  }

  private let repositoryURL: URL
  private let packagesJSONURL: URL
  private let transport: any ComposerRepositoryTransport
  private let metadataCacheValidityInterval: TimeInterval
  private let cacheDirectoryURL: URL?
  private var index: ComposerRepositoryIndex?
  private var indexLoadTask: Task<ComposerRepositoryIndex, Error>?
  private var packageCache: [String: CachedDocument] = [:]
  private var missingPackageFiles = Set<String>()

  public init(
    repositoryURL: URL,
    transport: any ComposerRepositoryTransport = URLSessionComposerRepositoryTransport(),
    metadataCacheValidityInterval: TimeInterval = 0,
    cacheDirectoryURL: URL? = nil
  ) throws {
    guard repositoryURL.scheme?.lowercased() == "https", repositoryURL.host != nil else {
      if repositoryURL.scheme?.lowercased() != "https" {
        throw ComposerRepositoryError.insecureURL(repositoryURL)
      }
      throw ComposerRepositoryError.invalidRepositoryURL
    }
    self.repositoryURL = repositoryURL
    self.packagesJSONURL = Self.makePackagesJSONURL(from: repositoryURL)
    self.transport = transport
    self.metadataCacheValidityInterval = max(0, metadataCacheValidityInterval)
    self.cacheDirectoryURL = cacheDirectoryURL
    if let cacheDirectoryURL {
      try FileManager.default.createDirectory(
        at: cacheDirectoryURL,
        withIntermediateDirectories: true
      )
    }
  }

  public func loadIndex(forceRefresh: Bool = false) async throws -> ComposerRepositoryIndex {
    if !forceRefresh, let index {
      return index
    }
    if !forceRefresh, let indexLoadTask {
      return try await indexLoadTask.value
    }
    let url = packagesJSONURL
    let transport = transport
    let task = Task<ComposerRepositoryIndex, Error> {
      try Self.validateSecure(url)
      var request = URLRequest(url: url)
      request.httpMethod = "GET"
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      let response = try await transport.response(for: request)
      try Self.validateSecure(response.finalURL)
      guard response.statusCode == 200 else {
        throw ComposerRepositoryError.unexpectedStatus(response.statusCode)
      }
      return try ComposerRepositoryIndex.decode(from: response.data)
    }
    indexLoadTask = task
    do {
      let decoded = try await task.value
      index = decoded
      indexLoadTask = nil
      return decoded
    } catch {
      indexLoadTask = nil
      throw error
    }
  }

  public func packages(
    named packageName: String,
    includeDevelopmentVersions: Bool = false
  ) async throws -> [ComposerRepositoryPackage] {
    let name = packageName.lowercased()
    guard ComposerPackageName.isValid(name), name == packageName else {
      throw ComposerRepositoryError.invalidPackages
    }

    let index = try await loadIndex()
    if let inline = try index.inlinePackages(named: name) {
      return inline.map { $0.withRepositoryNotificationURL(index.notificationURL) }
    }
    guard index.mayContain(package: name) else {
      return []
    }
    guard let template = index.metadataURLTemplate else {
      throw ComposerRepositoryError.missingMetadataURL
    }

    var packages = try await fetchPackages(
      fileName: name,
      expectedName: name,
      template: template
    )
    if includeDevelopmentVersions {
      packages += try await fetchPackages(
        fileName: name + "~dev",
        expectedName: name,
        template: template
      )
    }
    return packages.map { $0.withRepositoryNotificationURL(index.notificationURL) }
  }

  public func providerPackages(
    for virtualPackageName: String,
    includeDevelopmentVersions: Bool = false
  ) async throws -> [ComposerRepositoryPackage] {
    guard ComposerPackageName.isValid(virtualPackageName),
      virtualPackageName == virtualPackageName.lowercased()
    else {
      throw ComposerRepositoryError.invalidPackages
    }
    let index = try await loadIndex()
    guard let template = index.providersAPIURLTemplate else {
      return []
    }
    let url = try metadataURL(
      template: template,
      packageFileName: virtualPackageName
    )
    let response = try await fetch(url, cached: nil)
    if response.statusCode == 404 {
      return []
    }
    guard response.statusCode == 200,
      case .object(let root) = try JSONDecoder().decode(JSONValue.self, from: response.data),
      case .array(let providerValues)? = root["providers"]
    else {
      throw ComposerRepositoryError.invalidResponse
    }
    let providerNames = try providerValues.map { value -> String in
      guard case .object(let provider) = value,
        let name = provider["name"]?.stringValue,
        ComposerPackageName.isValid(name)
      else {
        throw ComposerRepositoryError.invalidResponse
      }
      return name
    }
    var result: [ComposerRepositoryPackage] = []
    for name in Set(providerNames).sorted() {
      let versions = try await packages(
        named: name,
        includeDevelopmentVersions: includeDevelopmentVersions
      )
      result += versions.filter { package in
        ((try? package.provides()) ?? [:])[virtualPackageName] != nil
          || ((try? package.replaces()) ?? [:])[virtualPackageName] != nil
      }
    }
    return result
  }

  private func fetchPackages(
    fileName: String,
    expectedName: String,
    template: String
  ) async throws -> [ComposerRepositoryPackage] {
    guard let data = try await fetchPackageDocument(fileName: fileName, template: template, allowStale: true) else {
      return []
    }
    return try decodePackages(data, expectedName: expectedName)
  }

  func policyDocument(named package: String) async throws -> [String: JSONValue] {
    let index = try await loadIndex()
    guard index.mayContain(package: package), let template = index.metadataURLTemplate,
      let data = try await fetchPackageDocument(fileName: package, template: template, allowStale: false)
    else { return [:] }
    guard let document = try JSONDecoder().decode(JSONValue.self, from: data).objectValue else {
      throw ComposerPolicyError.invalidResponse
    }
    return document
  }

  func policyFilterSummary() async throws -> [String: JSONValue]? {
    let index = try await loadIndex()
    guard let rawURL = index["filter"]?.objectValue?["summary-url"]?.stringValue,
      let url = URL(string: rawURL, relativeTo: repositoryURL.metadataBaseURL())?.absoluteURL
    else { return nil }
    let response = try await fetch(url, cached: nil)
    guard response.statusCode == 200,
      let lists = try JSONDecoder().decode(JSONValue.self, from: response.data).objectValue?["filter"]?.objectValue
    else { throw ComposerPolicyError.invalidResponse }
    return lists
  }

  private func fetchPackageDocument(
    fileName: String, template: String, allowStale: Bool
  ) async throws -> Data? {
    let url = try metadataURL(template: template, packageFileName: fileName)
    let cacheKey = fileName
    if missingPackageFiles.contains(cacheKey) {
      return nil
    }
    let cached = packageCache[cacheKey] ?? cachedDocumentFromDisk(for: cacheKey)
    if let cached, packageCache[cacheKey] == nil {
      packageCache[cacheKey] = cached
    }
    if let cached,
      metadataCacheValidityInterval > 0,
      Date().timeIntervalSince(cached.storedAt) < metadataCacheValidityInterval
    {
      return cached.data
    }
    let response: ComposerHTTPResponse
    do {
      response = try await fetch(url, cached: cached)
    } catch {
      try Task.checkCancellation()
      if allowStale, let cached {
        return cached.data
      }
      throw error
    }

    switch response.statusCode {
    case 200:
      missingPackageFiles.remove(cacheKey)
      let document = CachedDocument(
        data: response.data,
        lastModified: response.header(named: "last-modified"),
        storedAt: Date()
      )
      packageCache[cacheKey] = document
      storeCachedDocument(document, for: cacheKey)
      return document.data
    case 304:
      guard let cached else {
        throw ComposerRepositoryError.invalidResponse
      }
      let refreshed = CachedDocument(
        data: cached.data,
        lastModified: cached.lastModified,
        storedAt: Date()
      )
      packageCache[cacheKey] = refreshed
      storeCachedDocument(refreshed, for: cacheKey)
      return refreshed.data
    case 404:
      missingPackageFiles.insert(cacheKey)
      return nil
    default:
      throw ComposerRepositoryError.unexpectedStatus(response.statusCode)
    }
  }

  private func decodePackages(
    _ data: Data,
    expectedName: String
  ) throws -> [ComposerRepositoryPackage] {
    let value = try JSONDecoder().decode(JSONValue.self, from: data)
    guard case .object(let root) = value,
      case .object(let packageMap)? = root["packages"],
      let rawVersions = packageMap[expectedName]
    else {
      throw ComposerRepositoryError.invalidPackages
    }

    let versions: JSONValue
    if root["minified"] == .string("composer/2.0") {
      guard case .array(let values) = rawVersions else {
        throw ComposerRepositoryError.invalidPackages
      }
      versions = .array(try ComposerMetadataMinifier.expand(values))
    } else {
      versions = rawVersions
    }
    var packages = try ComposerRepositoryPackage.decodeCollection(
      versions,
      expectedName: expectedName
    )
    let prefix = "/packages/" + expectedName.replacingOccurrences(of: "/", with: "~1") + "/"
    var ordersByVersion: [String: [String: [String]]] = [:]
    for (path, order) in JSONKeyOrderParser.parse(data) where path.hasPrefix(prefix) {
      let suffix = path.dropFirst(prefix.count)
      guard let separator = suffix.firstIndex(of: "/") else { continue }
      let versionKey = String(suffix[..<separator])
      ordersByVersion[versionKey, default: [:]][String(suffix[separator...])] = order
    }

    switch rawVersions {
    case .array(let raw):
      var orders: [String: [String]] = [:]
      for index in packages.indices {
        if root["minified"] == .string("composer/2.0") {
          let changed = Set(raw[index].objectValue?.keys.map { "/" + $0 } ?? [])
          orders = orders.filter { path, _ in
            let topLevel = "/" + path.dropFirst().prefix { $0 != "/" }
            return !changed.contains(topLevel)
          }
        } else {
          orders.removeAll(keepingCapacity: true)
        }
        orders.merge(ordersByVersion[String(index)] ?? [:]) { _, new in new }
        packages[index].jsonKeyOrders = orders
      }
    case .object(let raw):
      for (index, key) in raw.keys.sorted().enumerated() {
        let escaped = key.replacingOccurrences(of: "~", with: "~0")
          .replacingOccurrences(of: "/", with: "~1")
        packages[index].jsonKeyOrders = ordersByVersion[escaped] ?? [:]
      }
    default:
      break
    }
    return packages
  }

  private func cachedDocumentFromDisk(for key: String) -> CachedDocument? {
    guard let url = cacheFileURL(for: key),
      let data = try? Data(contentsOf: url),
      let document = try? JSONDecoder().decode(CachedDocument.self, from: data)
    else {
      return nil
    }
    return document
  }

  private func storeCachedDocument(_ document: CachedDocument, for key: String) {
    guard let url = cacheFileURL(for: key),
      let data = try? JSONEncoder().encode(document)
    else {
      return
    }
    try? data.write(to: url, options: .atomic)
  }

  private func cacheFileURL(for key: String) -> URL? {
    guard let cacheDirectoryURL else {
      return nil
    }
    let digest = SHA256.hash(data: Data(key.utf8)).map {
      String(format: "%02x", $0)
    }.joined()
    return cacheDirectoryURL.appendingPathComponent(digest + ".json", isDirectory: false)
  }

  private func fetch(
    _ url: URL,
    cached: CachedDocument?
  ) async throws -> ComposerHTTPResponse {
    try Self.validateSecure(url)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let lastModified = cached?.lastModified {
      request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
    }
    let response = try await transport.response(for: request)
    try Self.validateSecure(response.finalURL)
    return response
  }

  private func metadataURL(
    template: String,
    packageFileName: String
  ) throws -> URL {
    guard template.contains("%package%") else {
      throw ComposerRepositoryError.invalidMetadataURL(template)
    }
    let path = template.replacingOccurrences(of: "%package%", with: packageFileName)
    let base = repositoryURL.metadataBaseURL()
    guard let url = URL(string: path, relativeTo: base)?.absoluteURL else {
      throw ComposerRepositoryError.invalidMetadataURL(template)
    }
    try Self.validateSecure(url)
    return url
  }

  private static func makePackagesJSONURL(from repositoryURL: URL) -> URL {
    if repositoryURL.pathExtension.lowercased() == "json" {
      return repositoryURL
    }
    return repositoryURL.appendingPathComponent("packages.json")
  }

  private static func validateSecure(_ url: URL) throws {
    guard url.scheme?.lowercased() == "https", url.host != nil else {
      throw ComposerRepositoryError.insecureURL(url)
    }
  }
}

extension URL {
  fileprivate func metadataBaseURL() -> URL {
    let base = pathExtension.lowercased() == "json" ? deletingLastPathComponent() : self
    guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
      return base
    }
    if !components.path.hasSuffix("/") {
      components.path += "/"
    }
    return components.url ?? base
  }
}
