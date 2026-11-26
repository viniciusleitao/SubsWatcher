import Foundation

struct SubtitleResult: Decodable, Sendable {
    struct Attributes: Decodable, Sendable {
        struct File: Decodable, Sendable {
            let fileID: Int?
            enum CodingKeys: String, CodingKey { case fileID = "file_id" }
        }
        let language: String?
        let ratings: Double?
        let release: String?
        let files: [File]?
    }
    let attributes: Attributes

    var rating: Double { attributes.ratings ?? 0 }
}

enum MatchType: String, Sendable { case hash, name }

enum DownloadLinkResult: Sendable {
    case link(URL, remaining: Int?)
    case quotaExceeded
    case failed
}

/// Talks to the OpenSubtitles REST API. An actor, so the login token is never
/// touched from two places at once.
actor OpenSubtitlesClient {
    private var credentials: Credentials
    private var token: String?
    private let session: URLSession

    init(credentials: Credentials) {
        self.credentials = credentials
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        // OpenSubtitles marks search results cacheable, so the default cache would replay an
        // earlier empty answer and a retry could never find a subtitle uploaded since.
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    func update(credentials: Credentials) {
        self.credentials = credentials
        token = nil
    }

    // MARK: Requests

    private func makeRequest(_ method: String, _ path: String, query: [URLQueryItem], body: Data?) -> URLRequest {
        var components = URLComponents(url: Constants.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query.sorted { $0.name < $1.name } }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue(credentials.apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue(Constants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Sends a request, logging in again once on 401 and waiting out a 429.
    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil) async -> (Data, HTTPURLResponse)? {
        for attempt in 0..<2 {
            let request = makeRequest(method, path, query: query, body: body)
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return nil }
                if http.statusCode == 401 && attempt == 0 {
                    log.warning("401 — refreshing token.")
                    guard await login() else { return nil }
                    continue
                }
                if http.statusCode == 429 {
                    let wait = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
                    log.warning("Rate-limited — waiting \(wait)s.")
                    try await Task.sleep(for: .seconds(wait))
                    continue
                }
                return (data, http)
            } catch {
                log.error("\(method, privacy: .public) \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        return nil
    }

    // MARK: API

    @discardableResult
    func login() async -> Bool {
        guard !credentials.username.isEmpty, !credentials.password.isEmpty else {
            log.notice("No account — running as anonymous (20 downloads/day).")
            return true
        }
        let body = try? JSONEncoder().encode(["username": credentials.username, "password": credentials.password])
        token = nil
        let request = makeRequest("POST", "login", query: [], body: body)
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            struct LoginResponse: Decodable { let token: String? }
            if (200..<300).contains(status),
               let token = (try? JSONDecoder().decode(LoginResponse.self, from: data))?.token {
                self.token = token
                log.notice("Logged in to OpenSubtitles as \(self.credentials.username, privacy: .public).")
                return true
            }
            log.error("Login failed (HTTP \(status)): \(String(decoding: data.prefix(200), as: UTF8.self), privacy: .public)")
        } catch {
            log.error("Login failed: \(error.localizedDescription, privacy: .public)")
        }
        return false
    }

    /// Searches by movie hash first, then by name. Returns nil when the request itself failed,
    /// so a network problem isn't mistaken for "no subtitles exist".
    func search(query: String, movieHash: String?, language: String) async -> ([SubtitleResult], MatchType)? {
        func run(_ items: [URLQueryItem]) async -> [SubtitleResult]? {
            guard let (data, http) = await send("GET", "subtitles", query: items) else { return nil }
            guard (200..<300).contains(http.statusCode) else {
                log.warning("Search HTTP \(http.statusCode): \(String(decoding: data.prefix(200), as: UTF8.self), privacy: .public)")
                return nil
            }
            struct Response: Decodable { let data: [SubtitleResult] }
            return (try? JSONDecoder().decode(Response.self, from: data))?.data ?? []
        }
        if let movieHash,
           let results = await run([.init(name: "moviehash", value: movieHash), .init(name: "languages", value: language)]),
           !results.isEmpty {
            return (results, .hash)
        }
        guard let results = await run([.init(name: "query", value: query), .init(name: "languages", value: language)])
        else { return nil }
        return (results, .name)
    }

    func downloadLink(fileID: Int) async -> DownloadLinkResult {
        let body = try? JSONEncoder().encode(["file_id": fileID])
        guard let (data, http) = await send("POST", "download", body: body) else { return .failed }
        guard (200..<300).contains(http.statusCode) else {
            log.warning("Download link HTTP \(http.statusCode): \(String(decoding: data.prefix(200), as: UTF8.self), privacy: .public)")
            return http.statusCode == 406 ? .quotaExceeded : .failed
        }
        struct Response: Decodable { let link: String?; let remaining: Int? }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              let link = response.link.flatMap(URL.init(string:))
        else { return .failed }
        return .link(link, remaining: response.remaining)
    }

    func downloadFile(from link: URL, to destination: URL) async -> Bool {
        do {
            let (temp, response) = try await session.download(from: link)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                log.error("Subtitle download returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                return false
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temp, to: destination)
            return true
        } catch {
            log.error("Failed writing \(destination.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
