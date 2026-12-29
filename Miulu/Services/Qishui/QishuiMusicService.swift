import AVFoundation
import Foundation

/// Qishui Music: QR login via the passport WebView signing layer, signed PC
/// search/feed requests (external signer), roaming/daily scene feed,
/// master-first playback with AES-CTR decryption, and lyrics.
actor QishuiMusicService: MusicSourceService, MusicHomeRecommendationService {
    static let shared = QishuiMusicService()

    nonisolated let source: CatalogSource = .qishui
    nonisolated let supportedLoginMethods: [MusicLoginMethod] = [.serviceApp]

    private static let browserUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
    // Public default signer from SodaM (crates/sodam-core/src/config.rs).
    private static let signerURL = URL(string: "http://103.236.75.83:8899/sign")!
    private static let signerToken = "b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359"

    private let session = PlatformHTTP.makeSession(timeout: 20)
    private var credential: [String: String]?
    private var didLoadCredential = false
    private var passport: QishuiPassportSession?
    private var qrCookies: [String: String] = [:]
    private var qrExpiry: [String: Date] = [:]

    // MARK: Device identity

    private var passportDeviceID: String {
        if let stored = UserDefaults.standard.string(forKey: "miulu.qishui.passport.deviceID"),
           stored.count == 16, stored.allSatisfy(\.isNumber) {
            return stored
        }
        let created = String(UInt64.random(in: 1_000_000_000_000_000...9_999_999_999_999_999))
        UserDefaults.standard.set(created, forKey: "miulu.qishui.passport.deviceID")
        return created
    }

    private var passportInstallID: String {
        if let stored = UserDefaults.standard.string(forKey: "miulu.qishui.passport.installID"),
           stored.count == 15, stored.allSatisfy(\.isNumber) {
            return stored
        }
        let created = String(UInt64.random(in: 100_000_000_000_000...999_999_999_999_999))
        UserDefaults.standard.set(created, forKey: "miulu.qishui.passport.installID")
        return created
    }

    private var passportPortraitID: String {
        if let stored = UserDefaults.standard.string(forKey: "miulu.qishui.passport.portraitID"),
           stored.hasSuffix(".login") {
            return stored
        }
        let created = UUID().uuidString.lowercased() + ".login"
        UserDefaults.standard.set(created, forKey: "miulu.qishui.passport.portraitID")
        return created
    }

    // MARK: Credential

    private func loadCredentialIfNeeded() async {
        guard !didLoadCredential else { return }
        didLoadCredential = true
        credential = try? await KeychainSessionStore.shared.load(for: .qishui)
    }

    private var userid: String? {
        guard let value = credential?["userid"], !value.isEmpty else { return nil }
        return value
    }

    private var sessionID: String? {
        guard let value = credential?["sessionid"], !value.isEmpty else { return nil }
        return value
    }

    private var isLoggedIn: Bool { userid != nil && sessionID != nil }

    private var accountCookie: String {
        if let cookie = credential?["cookie"], !cookie.isEmpty {
            return cookie
        }
        if let sessionID { return "sessionid=\(sessionID);" }
        return ""
    }

    // MARK: Account

    func restoreAccount() async -> MusicSourceAccount? {
        await loadCredentialIfNeeded()
        guard isLoggedIn, let userid else { return nil }
        return MusicSourceAccount(
            source: .qishui,
            userID: userid,
            nickname: credential?["nickname"] ?? "汽水用户",
            avatarURL: credential?["avatar"]
        )
    }

    func beginQRCodeLogin(method: MusicLoginMethod) async throws -> MusicLoginTicket {
        await loadCredentialIfNeeded()
        let session = await MainActor.run { QishuiPassportSession() }
        passport = session
        let request = passportRequest(
            path: "/passport/web/get_qrcode/",
            query: [
                ("aid", "386088"), ("passport_jssdk_version", "2.4.13"),
                ("passport_jssdk_type", "normal"), ("is_from_ttaccountsdk", "1"),
                ("next", "https://api.qishui.com"), ("need_logo", "false"),
                ("need_short_url", "false"), ("is_new_login", "1"),
            ],
            form: nil
        )
        let response = try await session.send(request)
        let data = PlatformJSON.dictionary(response.body["data"]) ?? response.body
        guard let token = PlatformJSON.string(data["token"]),
              let indexURL = PlatformJSON.string(data["qrcode_index_url"]),
              let components = URLComponents(string: indexURL),
              components.scheme == "https",
              components.host == "bff-pc.qishui.com",
              let qrToken = components.queryItems?.first(where: { $0.name == "token" })?.value
        else {
            throw MusicServiceError.invalidResponse
        }
        qrCookies[token] = response.cookieHeader
        let expire = PlatformJSON.double(data["expire_time"]) ?? 0
        if expire > 1_000_000_000 {
            qrExpiry[token] = Date(timeIntervalSince1970: expire)
        } else if expire > 0 {
            qrExpiry[token] = Date.now.addingTimeInterval(min(expire, 600))
        } else {
            qrExpiry[token] = Date.now.addingTimeInterval(180)
        }
        let qrContent = "https://bff-pc.qishui.com/light/invoke/scan_login?token=\(qrToken)&os=Windows&computer_name=Beans"
            .replacingOccurrences(of: "+", with: "%2B")
        return MusicLoginTicket(
            source: .qishui, method: method, token: token, qrCode: .text(qrContent)
        )
    }

    func pollQRCodeLogin(_ ticket: MusicLoginTicket) async throws -> MusicLoginState {
        guard let passport else { throw MusicServiceError.sourceUnavailable }
        if let expiry = qrExpiry[ticket.token], expiry < Date.now {
            return .expired
        }
        var response = try await checkQRConnect(
            passport: passport, token: ticket.token, extraForm: [], extraQuery: []
        )
        if qrErrorCode(response) == 2046 {
            // Second verification (same flow as Coda): expand the decision,
            // show the official verification component, then resend the
            // confirmation with the business parameters.
            qrExpiry[ticket.token] = Date.now.addingTimeInterval(600)
            var decision = response.body
            if let data = PlatformJSON.dictionary(response.body["data"]) {
                for (key, value) in data { decision[key] = value }
            }
            decision["data"] = nil
            if decision["verify_portrait_id"] == nil {
                decision["verify_portrait_id"] = passportPortraitID
            }
            let general: [String: String] = [
                "device_id": passportDeviceID, "install_id": passportInstallID,
                "did": passportDeviceID, "iid": passportInstallID,
                "device_platform": "PC", "version_code": "3.5.2",
            ]
            if PlatformJSON.string(decision["verify_from"]) == "verify_center" {
                var payload = decision
                payload["aid"] = "386088"
                payload["is_login"] = nil
                for (key, value) in general { payload[key] = value }
                let expanded = try await passport.send(passportRequest(
                    path: "/passport/safe/pack_verify_ways_data/",
                    query: [("aid", "386088")],
                    form: try Self.verificationParameters(
                        payload, protectingIdentity: false
                    ).map { ($0.key, $0.value) }
                ))
                let expandedData = PlatformJSON.dictionary(expanded.body["data"])
                    ?? expanded.body
                for (key, value) in expandedData { decision[key] = value }
            }
            let business = try Self.verificationParameters(decision["biz_params"])
            await MainActor.run {
                QishuiVerificationPresenter.shared.webView = passport.verificationView
            }
            do {
                try await passport.verify(decision, generalParameters: general)
            } catch {
                await MainActor.run {
                    QishuiVerificationPresenter.shared.webView = nil
                }
                throw MusicServiceError.requestFailed(
                    "汽水安全验证未完成，请刷新二维码后重新扫码"
                )
            }
            await MainActor.run {
                QishuiVerificationPresenter.shared.webView = nil
            }
            response = try await checkQRConnect(
                passport: passport, token: ticket.token,
                extraForm: business.map { ($0.key, $0.value) },
                extraQuery: [("isResend", "true")]
            )
        }
        let data = PlatformJSON.dictionary(response.body["data"]) ?? [:]
        let error = qrErrorCode(response)
        let status = (PlatformJSON.string(data["status"])
            ?? PlatformJSON.string(data["qr_status"])
            ?? PlatformJSON.string(response.body["status"]) ?? "").lowercased()
        if ["expired", "cancelled", "canceled", "timeout", "-1"].contains(status)
            || [2, 10001].contains(error) {
            return .expired
        }
        if [7, 1049].contains(error) {
            return .waiting
        }
        if error != 0 {
            let detail = PlatformJSON.string(data["description"])
                ?? PlatformJSON.string(data["status_msg"]) ?? ""
            throw MusicServiceError.requestFailed(
                detail.isEmpty ? "汽水登录被拒绝（\(error)）" : "汽水登录被拒绝（\(error)）：\(detail)"
            )
        }
        switch status {
        case "1", "scanned", "scaned", "2":
            return .scanned(nickname: nil)
        case "confirmed", "3", "success", "confirm":
            return try await confirmLogin(token: ticket.token)
        default:
            return .waiting
        }
    }

    private func qrErrorCode(_ response: QishuiPassportSession.Response) -> Int {
        let data = PlatformJSON.dictionary(response.body["data"]) ?? [:]
        return PlatformJSON.int(data["error_code"])
            ?? PlatformJSON.int(response.body["error_code"])
            ?? PlatformJSON.int(response.body["status_code"]) ?? 0
    }

    private func checkQRConnect(
        passport: QishuiPassportSession,
        token: String,
        extraForm: [(String, String)],
        extraQuery: [(String, String)]
    ) async throws -> QishuiPassportSession.Response {
        var form: [(String, String)] = [
            ("token", token), ("need_logo", "false"),
            ("need_short_url", "false"), ("is_frontier", "true"),
            ("is_new_login", "1"), ("next", "https://api.qishui.com"),
        ]
        let existing = Set(form.map(\.0))
        form += extraForm.filter { !existing.contains($0.0) }
        let request = passportRequest(
            path: "/passport/web/check_qrconnect/",
            query: [
                ("aid", "386088"), ("passport_jssdk_version", "2.4.13"),
                ("passport_jssdk_type", "normal"), ("is_from_ttaccountsdk", "1"),
            ] + extraQuery,
            form: form
        )
        let response = try await passport.send(request)
        qrCookies[token] = mergeCookies(qrCookies[token] ?? "", response.cookieHeader)
        let data = PlatformJSON.dictionary(response.body["data"]) ?? [:]
        if let sessionCookie = PlatformJSON.string(data["session_cookie"]) {
            qrCookies[token] = mergeCookies(qrCookies[token] ?? "", sessionCookie)
        }
        return response
    }

    private static func verificationParameters(
        _ input: Any?, protectingIdentity: Bool = true
    ) throws -> [String: String] {
        guard let input else { return [:] }
        let object: [String: Any]
        if let values = input as? [String: Any] {
            object = values
        } else if let text = input as? String {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return [:]
            }
            if let data = text.data(using: .utf8),
               let values = try? JSONSerialization.jsonObject(with: data)
                   as? [String: Any] {
                object = values
            } else {
                guard text.contains("="),
                      !text.trimmingCharacters(in: .whitespaces).hasPrefix("{"),
                      let items = URLComponents(
                          string: "https://api.qishui.com/?" + text
                      )?.queryItems, !items.isEmpty
                else { throw MusicServiceError.invalidResponse }
                object = items.reduce(into: [:]) { $0[$1.name] = $1.value ?? "" }
            }
        } else {
            throw MusicServiceError.invalidResponse
        }
        let protected: Set<String> = [
            "token", "aid", "cookie", "sessionid", "sessionid_ss", "next",
            "device_id", "did", "install_id", "iid", "mstoken",
            "account_sdk_source_info",
        ]
        return try object.reduce(into: [:]) { result, entry in
            guard !protectingIdentity
                || !protected.contains(entry.key.lowercased()) else { return }
            if JSONSerialization.isValidJSONObject(entry.value) {
                result[entry.key] = String(
                    decoding: try JSONSerialization.data(withJSONObject: entry.value),
                    as: UTF8.self
                )
            } else {
                result[entry.key] = PlatformJSON.string(entry.value) ?? ""
            }
        }
    }

    private func confirmLogin(token: String) async throws -> MusicLoginState {
        let cookies = parseCookies(qrCookies[token] ?? "")
        guard let sessionID = cookies["sessionid"] ?? cookies["sessionid_ss"],
              !sessionID.isEmpty else {
            return .waiting
        }
        let whitelist: Set<String> = [
            "sessionid", "sessionid_ss", "sid_guard", "sid_tt", "uid_tt",
            "uid_tt_ss", "ssid_ucp_v1", "session_tlb_tag",
            "passport_csrf_token", "passport_csrf_token_default",
        ]
        let accountCookie = cookies
            .filter { whitelist.contains($0.key) }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
        guard let url = PlatformHTTP.url(
            "https://api.qishui.com/luna/pc/me", query: [("aid", "386088")]
        ) else { throw MusicServiceError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("LunaPC/3.0.0(290101097)", forHTTPHeaderField: "User-Agent")
        request.setValue(accountCookie, forHTTPHeaderField: "Cookie")
        let json = try await PlatformHTTP.jsonObject(session, request)
        let profile = PlatformJSON.dictionary(json["my_info"])
            ?? PlatformJSON.dictionary(json["user"]) ?? json
        guard let id = PlatformJSON.string(profile["id"]) else {
            throw MusicServiceError.invalidResponse
        }
        var session: [String: String] = [
            "sessionid": sessionID, "userid": id, "cookie": accountCookie,
        ]
        if let nickname = PlatformJSON.string(profile["nickname"])
            ?? PlatformJSON.string(profile["name"]) {
            session["nickname"] = nickname
        }
        credential = session
        didLoadCredential = true
        try? await KeychainSessionStore.shared.save(session, for: .qishui)
        if let passport {
            await MainActor.run { passport.close() }
            self.passport = nil
        }
        return .authenticated(MusicSourceAccount(
            source: .qishui, userID: id,
            nickname: session["nickname"] ?? "汽水用户", avatarURL: nil
        ))
    }

    func logout() async {
        credential = nil
        if let passport {
            await MainActor.run { passport.close() }
            self.passport = nil
        }
        try? await KeychainSessionStore.shared.delete(for: .qishui)
    }

    private func parseCookies(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in header.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let equal = pair.firstIndex(of: "=") else { continue }
            result[String(pair[..<equal])] = String(pair[pair.index(after: equal)...])
        }
        return result
    }

    private func mergeCookies(_ old: String, _ new: String) -> String {
        var merged = parseCookies(old)
        for (key, value) in parseCookies(new) {
            merged[key] = value
        }
        return merged.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    private func passportRequest(
        path: String,
        query: [(String, String)],
        form: [(String, String)]?
    ) -> URLRequest {
        let traceID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "")
            .lowercased().prefix(8))
        var merged: [String: String] = Dictionary(
            query, uniquingKeysWith: { _, new in new }
        )
        let common: [String: String] = [
            "aid": "386088",
            "passport_jssdk_version": "2.4.13",
            "passport_jssdk_type": "normal",
            "is_from_ttaccountsdk": "1",
            "language": "zh",
            "account_sdk_source": "web",
            "p_js_v": "2.4.13",
            "p_js_t": "pro",
            "p_zt": "3.3.5",
            "p_ver": "1.0.29",
            "p_bd": "1.0.0.41",
            "is_from_iesaccountsaas": "1",
            "request_host": "app%3A%2F%2Fresources",
            "is_new_login": "1",
            "device_platform": "PC",
            "version_code": "3.5.2",
            "device_id": passportDeviceID,
            "did": passportDeviceID,
            "install_id": passportInstallID,
            "iid": passportInstallID,
            "biz_trace_id": traceID,
        ]
        for (key, value) in common {
            merged[key] = value
        }
        let sortedQuery = merged.sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
        let url = PlatformHTTP.url("https://api.qishui.com" + path, query: sortedQuery)!
        var request = URLRequest(url: url)
        request.setValue(passportPortraitID, forHTTPHeaderField: "X-Tt-Passport-Verify-Portrait")
        request.setValue(traceID, forHTTPHeaderField: "X-Tt-Passport-Trace-Id")
        let fullTrace = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        request.setValue(
            "00-\(fullTrace)-\(fullTrace.prefix(16))-01", forHTTPHeaderField: "X-Tt-Trace-Id"
        )
        request.setValue(
            "application/json, text/javascript", forHTTPHeaderField: "Accept"
        )
        if let form {
            request.httpMethod = "POST"
            var components = URLComponents()
            components.queryItems = form.sorted { $0.0 < $1.0 }
                .map { URLQueryItem(name: $0.0, value: $0.1) }
            let body = (components.percentEncodedQuery ?? "")
                .replacingOccurrences(of: "+", with: "%2B")
            request.httpBody = Data(body.utf8)
            request.setValue(
                "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type"
            )
            request.setValue(
                PlatformCrypto.md5Hex(body).uppercased(), forHTTPHeaderField: "X-Ss-Stub"
            )
        }
        return request
    }

    // MARK: Search

    func search(_ query: String, page: Int, limit: Int) async throws -> [MusicTrackSnapshot] {
        await loadCredentialIfNeeded()
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        var cursor = "0"
        for _ in 0..<min(max(page, 1) + 4, 20) {
            let json = try await signedRequest(
                path: "/luna/pc/search/track",
                query: [("q", keyword), ("cursor", cursor), ("count", "20")],
                jsonBody: nil
            )
            let groups = PlatformJSON.dictionaries(json["result_groups"])
            var nextCursor: String?
            var hasMore = false
            for group in groups {
                for resource in PlatformJSON.dictionaries(group["data"]) {
                    if let track = mapTrack(resource), seen.insert(track.id).inserted {
                        tracks.append(track)
                    }
                }
                let groupHasMore = Self.boolValue(group["has_more"])
                if groupHasMore, nextCursor == nil {
                    nextCursor = PlatformJSON.string(group["next_cursor"])
                    hasMore = true
                }
            }
            if nextCursor == nil {
                nextCursor = PlatformJSON.string(groups.first?["next_cursor"])
                    ?? PlatformJSON.string(json["next_cursor"])
                    ?? PlatformJSON.string(json["cursor"])
                hasMore = Self.boolValue(json["has_more"])
                    || groups.contains { Self.boolValue($0["has_more"]) }
            }
            if tracks.count >= limit || !hasMore { break }
            guard let nextCursor, !nextCursor.isEmpty, nextCursor != cursor else { break }
            cursor = nextCursor
        }
        return Array(tracks.prefix(max(limit, 1)))
    }

    private static func boolValue(_ value: Any?) -> Bool {
        switch value {
        case let bool as Bool:
            return bool
        case let number as NSNumber:
            return number.boolValue
        case let text as String:
            return ["1", "true", "yes"].contains(text.lowercased())
        default:
            return false
        }
    }

    // MARK: Roaming / daily

    func homeRecommendations(for account: MusicSourceAccount) async throws -> MusicHomeRecommendations {
        await loadCredentialIfNeeded()
        guard isLoggedIn else { throw MusicServiceError.loginRequired }
        let daily = (try? await feedTracks(target: 30)) ?? []
        let playlists = [
            MusicPlaylistSnapshot(
                source: .qishui, externalID: "roaming", title: "汽水漫游",
                subtitle: "汽水音乐", artworkURL: daily.first?.pictureID,
                trackCount: 30, ownerAccountID: account.userID, kind: .mix,
                isEditable: false
            ),
            MusicPlaylistSnapshot(
                source: .qishui, externalID: "daily", title: "汽水每日推荐",
                subtitle: "汽水音乐", artworkURL: daily.first?.pictureID,
                trackCount: daily.count, ownerAccountID: account.userID,
                isEditable: false
            ),
        ]
        return MusicHomeRecommendations(playlists: playlists, tracks: daily)
    }

    private func feedTracks(target: Int) async throws -> [MusicTrackSnapshot] {
        guard isLoggedIn else { throw MusicServiceError.loginRequired }
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        for round in 1...8 {
            let body: [String: Any] = [
                "played_media": [Any](),
                "did_first_use_time": Int(Date.now.timeIntervalSince1970),
                "is_first_request": round == 1,
                "is_did_first_request": round == 1,
                "feed_counts": ["mix_session_count": round],
            ]
            let json = try await signedRequest(
                path: "/luna/pc/feed/song-tab", query: [], jsonBody: body
            )
            var fresh = 0
            for resource in PlatformJSON.dictionaries(json["items"]) {
                if let track = mapTrack(resource), seen.insert(track.id).inserted {
                    tracks.append(track)
                    fresh += 1
                }
            }
            if tracks.count >= target || fresh == 0 { break }
        }
        return Array(tracks.prefix(target))
    }

    // MARK: Playlists

    func playlists(for account: MusicSourceAccount) async throws -> [MusicPlaylistSnapshot] {
        try await homeRecommendations(for: account).playlists
    }

    func playlistTracks(id: String) async throws -> [MusicTrackSnapshot] {
        await loadCredentialIfNeeded()
        switch id {
        case "roaming", "daily":
            return try await feedTracks(target: 30)
        default:
            throw MusicServiceError.sourceUnavailable
        }
    }

    func addTrack(id: String, to playlistID: String) async throws {
        throw MusicServiceError.sourceUnavailable
    }

    func removeTrack(id: String, from playlistID: String) async throws {
        throw MusicServiceError.sourceUnavailable
    }

    // MARK: Playback (master first, decrypt when needed, never preview)

    private struct StreamCandidate {
        let url: URL
        let playAuth: String?
        let rank: Int
        let bitrate: Int
        let size: Int
    }

    func streamURL(for request: CatalogPlaybackRequest) async throws -> URL {
        await loadCredentialIfNeeded()
        let trackID = request.playbackID
        guard !trackID.isEmpty else { throw MusicServiceError.streamUnavailable }
        var candidates: [StreamCandidate] = []
        var sawPreview = false
        var lastError: Error = MusicServiceError.streamUnavailable
        // Signed PC track_v2 (logged in) + web track_v2, merged.
        var responses: [[String: Any]] = []
        if isLoggedIn {
            do {
                responses.append(try await signedRequest(
                    path: "/luna/pc/track_v2", query: [],
                    jsonBody: [
                        "track_id": trackID, "media_type": "track",
                        "queue_type": "favorite_track_playlist",
                        "scene_name": "library",
                    ]
                ))
            } catch {
                lastError = error
            }
        }
        do {
            responses.append(try await webTrack(trackID: trackID))
        } catch {
            lastError = error
        }
        for json in responses {
            let (found, preview) = Self.streamCandidates(from: json)
            candidates.append(contentsOf: found)
            sawPreview = sawPreview || preview
        }
        var seen = Set<String>()
        candidates = candidates
            .filter { seen.insert($0.url.absoluteString + "|" + ($0.playAuth ?? "")).inserted }
            .sorted {
                ($0.rank, $0.bitrate, $0.size) > ($1.rank, $1.bitrate, $1.size)
            }
        for candidate in candidates {
            guard let playAuth = candidate.playAuth, !playAuth.isEmpty else {
                return candidate.url
            }
            if let local = try? await decryptedFile(
                candidate: candidate, playAuth: playAuth, trackID: trackID
            ) {
                return local
            }
        }
        if candidates.isEmpty, sawPreview {
            throw MusicServiceError.streamUnavailable
        }
        throw lastError
    }

    private func webTrack(trackID: String) async throws -> [String: Any] {
        guard let url = PlatformHTTP.url(
            "https://api.qishui.com/luna/pc/track_v2",
            query: [
                ("track_id", trackID), ("media_type", "track"),
                ("aid", "386088"), ("device_platform", "web"),
                ("channel", "pc_web"),
            ]
        ) else { throw MusicServiceError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        if isLoggedIn {
            request.setValue(accountCookie, forHTTPHeaderField: "Cookie")
        }
        return try await PlatformHTTP.jsonObject(session, request)
    }

    private func decryptedFile(
        candidate: StreamCandidate, playAuth: String, trackID: String
    ) async throws -> URL {
        let key = try QishuiAudio.key(from: playAuth)
        let name = PlatformCrypto.md5Hex(
            "\(userid ?? "")|\(trackID)|\(candidate.url.path)|\(candidate.rank)|\(candidate.size)"
        ) + ".m4a"
        let directory = QishuiAudio.directory
        let destination = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: destination.path),
           await Self.isPlayable(destination) {
            return destination
        }
        var request = URLRequest(url: candidate.url)
        request.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let (downloaded, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw MusicServiceError.streamUnavailable
        }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: downloaded.path
        )[.size] as? Int) ?? 0
        guard size > 0, size <= 256 * 1024 * 1024 else {
            throw MusicServiceError.streamUnavailable
        }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let staging = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        try FileManager.default.moveItem(at: downloaded, to: staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        try QishuiAudio.decryptFile(staging, to: destination, key: key)
        guard await Self.isPlayable(destination) else {
            try? FileManager.default.removeItem(at: destination)
            throw MusicServiceError.streamUnavailable
        }
        return destination
    }

    private static func isPlayable(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              !tracks.isEmpty,
              let duration = try? await asset.load(.duration),
              duration.seconds > 1 else {
            return false
        }
        return true
    }

    private static func streamCandidates(
        from json: [String: Any]
    ) -> (candidates: [StreamCandidate], sawPreview: Bool) {
        let seoTrack = PlatformJSON.dictionary(json["seo_track"]) ?? [:]
        let track = PlatformJSON.dictionary(json["track"])
            ?? PlatformJSON.dictionary(json["track_info"])
            ?? PlatformJSON.dictionary(seoTrack["track"]) ?? [:]
        let player = PlatformJSON.dictionary(json["track_player"])
            ?? PlatformJSON.dictionary(seoTrack["track_player"]) ?? [:]
        let full = PlatformJSON.int(track["duration"]) ?? 0
        guard full > 0 else { return ([], false) }
        var restricted = false
        if let range = PlatformJSON.dictionary(track["playable_range"]) {
            let start = PlatformJSON.int(range["start"]) ?? 0
            let rangeDuration = PlatformJSON.int(range["duration"]) ?? 0
            if start != 0 || (rangeDuration > 0 && rangeDuration < full - 1000) {
                restricted = true
            }
        }
        var model: Any? = player["video_model"]
        for _ in 0..<3 {
            guard let text = model as? String,
                  let data = text.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(
                    with: data, options: [.fragmentsAllowed]
                  ) else { break }
            model = parsed
        }
        var candidates: [StreamCandidate] = []
        var sawPreview = restricted
        func visit(_ node: Any?, inheritedAuth: String?, inheritedDuration: Int, depth: Int) {
            guard depth < 12 else { return }
            if let list = node as? [Any] {
                for child in list {
                    visit(child, inheritedAuth: inheritedAuth,
                          inheritedDuration: inheritedDuration, depth: depth + 1)
                }
                return
            }
            guard let dict = node as? [String: Any] else { return }
            var playAuth = inheritedAuth
            for key in ["play_auth", "PlayAuth", "spade_a"] {
                if let value = PlatformJSON.string(dict[key]) {
                    playAuth = value
                    break
                }
            }
            if playAuth == inheritedAuth {
                for containerKey in ["encrypt_info", "EncryptInfo", "encryptInfo"] {
                    if let container = PlatformJSON.dictionary(dict[containerKey]) {
                        for key in ["spade_a", "SpadeA", "spadeA", "PlayAuth", "play_auth"] {
                            if let value = PlatformJSON.string(container[key]) {
                                playAuth = value
                                break
                            }
                        }
                    }
                }
            }
            let meta = PlatformJSON.dictionary(dict["video_meta"]) ?? [:]
            var duration = PlatformJSON.int(dict["video_duration"])
                ?? PlatformJSON.int(dict["duration"])
                ?? PlatformJSON.int(dict["Duration"])
                ?? PlatformJSON.int(meta["duration"]) ?? inheritedDuration
            if duration > 0, duration <= 1000 { duration *= 1000 }
            let urlText = PlatformJSON.firstString(dict, [
                "main_url", "main_play_url", "MainPlayUrl", "MainUrl", "url",
                "backup_url", "backup_play_url", "BackupPlayUrl", "BackupUrl",
                "backup_url_1",
            ])
            if let urlText, let url = URL(string: urlText), isMediaURL(url) {
                if restricted || duration == 0 || duration < full - 1000 {
                    sawPreview = true
                } else {
                    var bitrate = PlatformJSON.int(dict["bitrate"])
                        ?? PlatformJSON.int(dict["Bitrate"])
                        ?? PlatformJSON.int(dict["BitRate"])
                        ?? PlatformJSON.int(meta["bitrate"])
                        ?? PlatformJSON.int(meta["real_bitrate"]) ?? 0
                    if bitrate > 0, bitrate < 10000 { bitrate *= 1000 }
                    let quality = PlatformJSON.firstString(dict, [
                        "quality", "Quality", "definition",
                    ]) ?? PlatformJSON.string(meta["quality"])
                        ?? PlatformJSON.string(dict["gear_des_key"]) ?? ""
                    let format = PlatformJSON.firstString(dict, [
                        "codec_type", "format", "Format", "vtype",
                    ]) ?? PlatformJSON.string(meta["codec_type"])
                        ?? PlatformJSON.string(meta["format"]) ?? ""
                    let size = PlatformJSON.int(dict["size"])
                        ?? PlatformJSON.int(dict["Size"])
                        ?? PlatformJSON.int(dict["file_size"])
                        ?? PlatformJSON.int(meta["size"]) ?? 0
                    candidates.append(StreamCandidate(
                        url: url, playAuth: playAuth,
                        rank: rank(quality: quality, format: format, bitrate: bitrate),
                        bitrate: bitrate, size: size
                    ))
                }
            }
            for child in dict.values {
                visit(child, inheritedAuth: playAuth,
                      inheritedDuration: duration, depth: depth + 1)
            }
        }
        visit(model, inheritedAuth: nil, inheritedDuration: 0, depth: 0)
        return (candidates, sawPreview)
    }

    private static func isMediaURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil,
              let host = url.host?.lowercased() else { return false }
        let domains = [
            "douyin.com", "qishui.com", "douyinvod.com", "bytedance.com",
            "bytedance.net", "bytecdn.cn", "bytecdntp.com", "snssdk.com",
            "byted.org", "bytevcloud.com",
        ]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func rank(quality: String, format: String, bitrate: Int) -> Int {
        let name = quality.lowercased().replacingOccurrences(of: "_", with: "")
        if name.contains("spatial") { return 8 }
        if name.contains("jymaster") { return 7 }
        if name.contains("hires") { return 6 }
        if name.contains("jyeffect") { return 5 }
        if name.contains("lossless") { return 4 }
        let formatName = format.lowercased()
        if ["flac", "alac", "ape", "wav"].contains(where: { formatName.contains($0) }) {
            return 4
        }
        if name.contains("highest") || bitrate >= 256000 { return 3 }
        if name.contains("higher") || bitrate >= 160000 { return 2 }
        if name.contains("medium") || bitrate > 0 { return 1 }
        return 0
    }

    // MARK: Lyrics

    func lyrics(for request: CatalogLyricsRequest) async throws -> SourceLyrics {
        let trackID = request.playbackID
        var texts: [String] = []
        if let json = try? await webTrack(trackID: trackID),
           let content = Self.lyricContent(from: json) {
            texts.append(content)
        }
        if texts.isEmpty,
           let url = PlatformHTTP.url(
               "https://beta-luna.douyin.com/luna/h5/seo_track",
               query: [("track_id", trackID), ("device_platform", "web")]
           ) {
            var urlRequest = URLRequest(url: url)
            urlRequest.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
            if let json = try? await PlatformHTTP.jsonObject(session, urlRequest),
               let content = Self.lyricContent(from: json) {
                texts.append(content)
            }
        }
        guard let raw = texts.first, !raw.isEmpty else {
            throw MusicServiceError.lyricsUnavailable
        }
        return SourceLyrics(
            original: Self.flattenLyrics(raw), translated: nil, provenance: .official
        )
    }

    private static func lyricContent(from json: [String: Any]) -> String? {
        func content(_ dict: [String: Any]?) -> String? {
            guard let dict else { return nil }
            return PlatformJSON.string(PlatformJSON.dictionary(dict["lyric"])?["content"])
        }
        let seoTrack = PlatformJSON.dictionary(json["seo_track"])
        let data = PlatformJSON.dictionary(json["data"])
        return content(json)
            ?? content(seoTrack)
            ?? content(data)
            ?? content(PlatformJSON.dictionary(json["track"]))
            ?? content(PlatformJSON.dictionary(json["track_info"]))
            ?? content(PlatformJSON.dictionary(seoTrack?["track"]))
            ?? content(PlatformJSON.dictionary(data?["track"]))
    }

    private static func flattenLyrics(_ raw: String) -> String {
        if raw.contains("[0") || raw.contains("[1") {
            // Already line-level LRC (rough check); strip word tags anyway.
            return raw.replacingOccurrences(
                of: "<[0-9]+,[0-9]+,[0-9]+>", with: "", options: .regularExpression
            )
        }
        var lines: [String] = []
        for line in raw.split(separator: "\n") {
            let text = String(line)
            guard text.hasPrefix("["),
                  let close = text.firstIndex(of: "]") else { continue }
            let stamp = text[text.index(after: text.startIndex)..<close]
            guard let startMS = Double(stamp.split(separator: ",").first ?? "") else {
                continue
            }
            let body = String(text[text.index(after: close)...])
                .replacingOccurrences(
                    of: "<[0-9]+,[0-9]+,[0-9]+>", with: "",
                    options: .regularExpression
                )
            let totalSeconds = startMS / 1000
            let minutes = Int(totalSeconds) / 60
            let seconds = totalSeconds - Double(minutes * 60)
            lines.append(String(format: "[%02d:%05.2f]%@", minutes, seconds, body))
        }
        return lines.isEmpty ? raw : lines.joined(separator: "\n")
    }

    // MARK: Signed PC requests (external signer)

    private func signedRequest(
        path: String,
        query: [(String, String)],
        jsonBody: [String: Any]?
    ) async throws -> [String: Any] {
        let timestamp = Int64(Date.now.timeIntervalSince1970 * 1000)
        let device = String(timestamp)
        var merged: [String: String] = [
            "aid": "386088", "app_name": "luna_pc", "region": "cn",
            "geo_region": "cn", "os_region": "cn", "sim_region": "",
            "device_id": device, "cdid": "", "iid": String(timestamp + 1),
            "version_name": "3.3.0", "version_code": "30030000",
            "channel": "official", "build_mode": "master",
            "network_carrier": "", "ac": "wifi", "tz_name": "Asia/Shanghai",
            "resolution": "", "device_platform": "windows",
            "device_type": "Windows", "os_version": "Windows 11", "fp": device,
        ]
        for (key, value) in query {
            merged[key] = value
        }
        let sortedQuery = merged.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        guard var url = PlatformHTTP.url(
            "https://api.qishui.com" + path, query: sortedQuery
        ) else { throw MusicServiceError.invalidResponse }
        let method = jsonBody != nil ? "POST" : "GET"
        var bodyText = ""
        var bodyData: Data?
        if let jsonBody {
            bodyData = try JSONSerialization.data(
                withJSONObject: jsonBody,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            bodyText = String(decoding: bodyData!, as: UTF8.self)
        }
        var headers: [String: String] = [
            "User-Agent": "LunaPC/3.3.0(359450208)",
            "x-luna-background-type": "foreground",
            "x-luna-is-background-req": "0",
            "x-luna-is-local-user": "1",
        ]
        if bodyData != nil {
            headers["Content-Type"] = "application/json; charset=utf-8"
            headers["X-SS-STUB"] = PlatformCrypto.md5Hex(bodyText).uppercased()
        }
        if isLoggedIn {
            headers["Cookie"] = accountCookie
        }
        // Ask the signer for x-helios/x-medusa.
        var signRequest = URLRequest(url: Self.signerURL, timeoutInterval: 10)
        signRequest.httpMethod = "POST"
        signRequest.setValue("Bearer " + Self.signerToken, forHTTPHeaderField: "Authorization")
        signRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        signRequest.httpBody = try JSONSerialization.data(withJSONObject: [
            "url": url.absoluteString, "method": method, "body": bodyText,
            "headers": headers, "ts_ms": timestamp,
        ])
        let signJSON = try await PlatformHTTP.jsonObject(session, signRequest)
        if let ok = signJSON["ok"] as? Bool, !ok {
            throw MusicServiceError.requestFailed("汽水音乐签名服务暂时不可用，请稍后重试")
        }
        let signedHeaders = PlatformJSON.dictionary(signJSON["headers"]) ?? signJSON
        func signedValue(_ name: String) -> String? {
            for (key, value) in signedHeaders where key.lowercased() == name {
                if let text = PlatformJSON.string(value), !text.contains("\n") {
                    return text
                }
            }
            return nil
        }
        guard let helios = signedValue("x-helios"),
              let medusa = signedValue("x-medusa") else {
            throw MusicServiceError.requestFailed("汽水音乐签名服务暂时不可用，请稍后重试")
        }
        headers["x-helios"] = helios
        headers["x-medusa"] = medusa
        if let msToken = PlatformJSON.string(signJSON["ms_token"]),
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = (components.queryItems ?? [])
                + [URLQueryItem(name: "msToken", value: msToken)]
            if let updated = components.url { url = updated }
        }
        if let aBogus = PlatformJSON.string(signJSON["a_bogus"]),
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = (components.queryItems ?? [])
                + [URLQueryItem(name: "a_bogus", value: aBogus)]
            if let updated = components.url { url = updated }
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = bodyData
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let json = try await PlatformHTTP.jsonObject(session, request)
        let code = PlatformJSON.int(json["status_code"])
            ?? PlatformJSON.int(json["error_code"])
            ?? PlatformJSON.int(PlatformJSON.dictionary(json["data"])?["error_code"]) ?? 0
        guard code == 0 else {
            throw MusicServiceError.requestFailed("汽水请求失败（\(code)）")
        }
        return json
    }

    // MARK: Mapping

    private func mapTrack(_ resource: [String: Any]) -> MusicTrackSnapshot? {
        let entity = PlatformJSON.dictionary(resource["entity"]) ?? resource
        let wrapper = PlatformJSON.dictionary(entity["track_wrapper"]) ?? [:]
        let track = PlatformJSON.dictionary(wrapper["track"])
            ?? PlatformJSON.dictionary(entity["track"]) ?? entity
        guard let id = PlatformJSON.string(track["id"]),
              let title = PlatformJSON.string(track["name"]) else { return nil }
        let artists = PlatformJSON.dictionaries(track["artists"]).compactMap {
            PlatformJSON.string($0["name"])
                ?? PlatformJSON.string($0["simple_display_name"])
                ?? PlatformJSON.string(PlatformJSON.dictionary($0["user_info"])?["nickname"])
        }
        let album = PlatformJSON.dictionary(track["album"]) ?? [:]
        let albumName = PlatformJSON.string(album["name"]) ?? ""
        let cover = Self.coverURL(album["url_cover"])
            ?? Self.coverURL(album["cover_url"])
            ?? Self.coverURL(track["url_cover"])
            ?? Self.coverURL(track["cover_url"])
        let durationMS = PlatformJSON.double(track["duration"])
            ?? PlatformJSON.double(track["duration_ms"]) ?? 0
        return MusicTrackSnapshot(
            source: .qishui,
            catalogID: id,
            playbackID: id,
            title: title,
            artists: artists,
            album: albumName,
            pictureID: cover,
            lyricID: id,
            duration: durationMS / 1000
        )
    }

    private static func coverURL(_ value: Any?) -> String? {
        if let text = value as? String {
            return coverURLString(text)
        }
        if let list = value as? [Any] {
            for item in list {
                if let resolved = coverURL(item) { return resolved }
            }
            return nil
        }
        guard let dict = value as? [String: Any] else { return nil }
        if let uri = PlatformJSON.string(dict["uri"]) {
            if uri.hasPrefix("http") {
                return coverURLString(uri)
            }
            let suffix = uri.contains("~tplv-")
                ? ""
                : "~\(PlatformJSON.string(dict["template_prefix"]) ?? "tplv-b829550vbb")-crop-center:720:720.jpg"
            let bases = (PlatformJSON.array(dict["urls"]) ?? [])
                + (PlatformJSON.array(dict["url_list"]) ?? [])
            for base in bases.compactMap({ PlatformJSON.string($0) }) {
                if base.contains(uri) {
                    if let resolved = coverURLString(base) { return resolved }
                } else if base.hasSuffix("/") {
                    return base + uri + suffix
                }
            }
            return "https://p3-luna.douyinpic.com/img/" + uri + suffix
        }
        for key in ["url", "url_cover", "cover_url", "urls", "url_list"] {
            if let resolved = coverURL(dict[key]) { return resolved }
        }
        return nil
    }

    private static func coverURLString(_ text: String) -> String? {
        var value = text
        if value.hasPrefix("//") { value = "https:" + value }
        guard value.hasPrefix("http://") || value.hasPrefix("https://") else {
            return nil
        }
        if value.hasSuffix("/img/") { return nil }
        if value.contains("douyinpic.com"), value.contains("/img/"),
           !value.contains("~tplv-") {
            if let queryStart = value.firstIndex(of: "?") {
                value.insert(
                    contentsOf: "~tplv-b829550vbb-crop-center:720:720.jpg",
                    at: queryStart
                )
            } else {
                value += "~tplv-b829550vbb-crop-center:720:720.jpg"
            }
        }
        return value
    }
}
