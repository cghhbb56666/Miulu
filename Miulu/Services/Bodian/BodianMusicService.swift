import Foundation

/// Bodian Music (Kuwo family, desktop protocol): QR login, search,
/// roaming, daily recommendations, FLAC-first playback and lyrics.
/// Credentials are userid + token; requests carry a local MD5 signature.
actor BodianMusicService: MusicSourceService, MusicHomeRecommendationService {
    static let shared = BodianMusicService()

    nonisolated let source: CatalogSource = .bodian
    nonisolated let supportedLoginMethods: [MusicLoginMethod] = [.serviceApp]

    private let session = PlatformHTTP.makeSession(timeout: 15)
    private var credential: [String: String]?
    private var didLoadCredential = false

    private var deviceID: String {
        if let stored = UserDefaults.standard.string(forKey: "miulu.bodian.device.v1"),
           stored.count == 32 {
            return stored
        }
        let created = PlatformCrypto.randomHex(bytes: 16)
        UserDefaults.standard.set(created, forKey: "miulu.bodian.device.v1")
        return created
    }

    private func loadCredentialIfNeeded() async {
        guard !didLoadCredential else { return }
        didLoadCredential = true
        credential = try? await KeychainSessionStore.shared.load(for: .bodian)
    }

    private var userid: String? {
        guard let value = credential?["userid"], !value.isEmpty else { return nil }
        return value
    }

    private var token: String? {
        guard let value = credential?["token"], !value.isEmpty else { return nil }
        return value
    }

    private var isLoggedIn: Bool { userid != nil && token != nil }

    // MARK: Account

    func restoreAccount() async -> MusicSourceAccount? {
        await loadCredentialIfNeeded()
        guard isLoggedIn, let userid else { return nil }
        return MusicSourceAccount(
            source: .bodian,
            userID: userid,
            nickname: credential?["nickname"] ?? "波点用户",
            avatarURL: credential?["avatar"]
        )
    }

    func beginQRCodeLogin(method: MusicLoginMethod) async throws -> MusicLoginTicket {
        let json = try await request(
            path: "/api/ucenter/login/qrCode", signed: true, anonymous: true
        )
        guard let key = PlatformJSON.string(PlatformJSON.dictionary(json["data"])?["qrCode"]) else {
            throw MusicServiceError.invalidResponse
        }
        return MusicLoginTicket(
            source: .bodian,
            method: method,
            token: key,
            qrCode: .text(
                "https://bodian-oia.kuwo.cn/bodian/download.html?pageName=login_pc&pt=3&id=\(key)"
            )
        )
    }

    func pollQRCodeLogin(_ ticket: MusicLoginTicket) async throws -> MusicLoginState {
        let json = try await request(
            path: "/api/ucenter/login/qrCodeStatus",
            query: [("qrCode", ticket.token)],
            signed: true, anonymous: true
        )
        switch PlatformJSON.int(PlatformJSON.dictionary(json["data"])?["status"]) {
        case 1:
            return .waiting
        case 2:
            return .expired
        case 3:
            return try await exchangeLogin(key: ticket.token)
        default:
            throw MusicServiceError.invalidResponse
        }
    }

    private func exchangeLogin(key: String) async throws -> MusicLoginState {
        let json: [String: Any]
        do {
            json = try await request(
                path: "/api/ucenter/users/login",
                signed: true, anonymous: true,
                jsonBody: ["authType": 10, "qrCode": key]
            )
        } catch let error as MusicServiceError {
            // 11027 = scanned but not yet confirmed in the app.
            if case .requestFailed(let message) = error, message.contains("11027") {
                return .scanned(nickname: nil)
            }
            throw error
        }
        guard let login = PlatformJSON.dictionary(json["data"]),
              let loginToken = PlatformJSON.string(login["token"]) else {
            throw MusicServiceError.invalidResponse
        }
        let user = PlatformJSON.dictionary(login["userInfo"])
            ?? PlatformJSON.dictionary(login["user"]) ?? [:]
        let candidates = [
            PlatformJSON.string(login["id"]), PlatformJSON.string(login["uid"]),
            PlatformJSON.string(user["id"]), PlatformJSON.string(user["uid"]),
        ].compactMap { $0 }
        guard let userid = candidates.first,
              candidates.allSatisfy({ $0 == userid }),
              userid.allSatisfy(\.isNumber), !userid.hasPrefix("0") else {
            throw MusicServiceError.invalidResponse
        }
        var session: [String: String] = ["userid": userid, "token": loginToken]
        if let nickname = PlatformJSON.string(user["nickname"]) {
            session["nickname"] = nickname
        }
        if let avatar = PlatformJSON.string(user["headImg"]) ?? PlatformJSON.string(user["avatarUrl"]) {
            session["avatar"] = avatar
        }
        credential = session
        didLoadCredential = true
        try? await KeychainSessionStore.shared.save(session, for: .bodian)
        return .authenticated(MusicSourceAccount(
            source: .bodian,
            userID: userid,
            nickname: session["nickname"] ?? "波点用户",
            avatarURL: session["avatar"]
        ))
    }

    func logout() async {
        credential = nil
        try? await KeychainSessionStore.shared.delete(for: .bodian)
    }

    // MARK: Search / roaming / daily

    func search(_ query: String, page: Int, limit: Int) async throws -> [MusicTrackSnapshot] {
        await loadCredentialIfNeeded()
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return [] }
        let json = try await request(
            path: "/api/search/music/list",
            query: [
                ("keyword", keyword), ("correct", "1"),
                ("pn", String(max(page - 1, 0))),
                ("rn", String(min(max(limit, 1), 100))),
            ]
        )
        return mapTracks(PlatformJSON.dictionaries(
            PlatformJSON.dictionary(json["data"])?["resultList"]
        ))
    }

    func homeRecommendations(for account: MusicSourceAccount) async throws -> MusicHomeRecommendations {
        await loadCredentialIfNeeded()
        guard isLoggedIn else { throw MusicServiceError.loginRequired }
        let daily = (try? await dailyTracks(limit: 30)) ?? []
        let playlists = [
            MusicPlaylistSnapshot(
                source: .bodian, externalID: "roaming", title: "波点漫游",
                subtitle: "波点音乐", artworkURL: daily.first?.pictureID,
                trackCount: 30, ownerAccountID: account.userID, kind: .mix,
                isEditable: false
            ),
            MusicPlaylistSnapshot(
                source: .bodian, externalID: "daily", title: "波点每日推荐",
                subtitle: "波点音乐", artworkURL: daily.first?.pictureID,
                trackCount: daily.count, ownerAccountID: account.userID,
                isEditable: false
            ),
        ]
        return MusicHomeRecommendations(playlists: playlists, tracks: daily)
    }

    private func roamingTracks(target: Int) async throws -> [MusicTrackSnapshot] {
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        for _ in 0..<4 {
            let json = try await request(path: "/api/service/music/recommendList")
            let mapped = mapTracks(PlatformJSON.dictionaries(
                PlatformJSON.dictionary(json["data"])?["musicList"]
            ))
            let fresh = mapped.filter { seen.insert($0.id).inserted }
            tracks.append(contentsOf: fresh)
            if tracks.count >= target || fresh.isEmpty { break }
        }
        return Array(tracks.prefix(target))
    }

    private func dailyTracks(limit: Int) async throws -> [MusicTrackSnapshot] {
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        func append(_ rows: [[String: Any]]) {
            for track in mapTracks(rows) where seen.insert(track.id).inserted {
                tracks.append(track)
            }
        }
        let main = try await request(
            path: "/api/service/home/module", query: [("moduleId", "3")]
        )
        append(PlatformJSON.dictionaries(
            PlatformJSON.dictionary(main["data"])?["musicList"]
        ))
        if tracks.count < limit,
           let index = try? await request(path: "/api/service/home/index") {
            let modules = PlatformJSON.dictionaries(
                PlatformJSON.dictionary(index["data"])?["moduleList"]
            )
            for type in [10, 3] where tracks.count < limit {
                guard let module = modules.first(where: {
                    PlatformJSON.int($0["type"]) == type
                }), let moduleID = PlatformJSON.string(module["id"]) else { continue }
                if let json = try? await request(
                    path: "/api/service/home/module", query: [("moduleId", moduleID)]
                ) {
                    append(PlatformJSON.dictionaries(
                        PlatformJSON.dictionary(json["data"])?["musicList"]
                    ))
                }
            }
        }
        return Array(tracks.prefix(limit))
    }

    // MARK: Playlists

    func playlists(for account: MusicSourceAccount) async throws -> [MusicPlaylistSnapshot] {
        try await homeRecommendations(for: account).playlists
    }

    func playlistTracks(id: String) async throws -> [MusicTrackSnapshot] {
        await loadCredentialIfNeeded()
        switch id {
        case "roaming":
            return try await roamingTracks(target: 30)
        case "daily":
            return try await dailyTracks(limit: 30)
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

    // MARK: Playback (FLAC first, never preview)

    func streamURL(for playback: CatalogPlaybackRequest) async throws -> URL {
        await loadCredentialIfNeeded()
        // playbackID: musicId|freeSign
        let parts = playback.playbackID.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let musicID = parts.first, !musicID.isEmpty else {
            throw MusicServiceError.streamUnavailable
        }
        let freeSign = parts.count > 1 ? parts[1] : ""
        let right = try await request(
            path: "/api/play/music/v2/checkRight",
            query: [("musicId", musicID), ("freeSign", freeSign)],
            signed: true
        )
        switch PlatformJSON.int(PlatformJSON.dictionary(right["data"])?["status"]) {
        case 3:
            // Preview only: refuse rather than play a clip.
            throw MusicServiceError.streamUnavailable
        case 7, nil:
            throw isLoggedIn
                ? MusicServiceError.streamUnavailable
                : MusicServiceError.loginRequired
        default:
            break
        }
        var lastError: Error = MusicServiceError.streamUnavailable
        for (format, br) in [("flac", "2000kflac"), ("mp3", "320kmp3"), ("mp3", "128kmp3")] {
            do {
                let json = try await request(
                    path: "/api/play/music/v2/audioUrl",
                    query: [
                        ("devId", deviceID), ("musicId", musicID),
                        ("format", format), ("br", br), ("freeSign", freeSign),
                    ],
                    signed: true
                )
                guard let data = PlatformJSON.dictionary(json["data"]) else { continue }
                let served = PlatformJSON.double(data["duration"]) ?? 0
                // Preview-clip heuristic: served far shorter than the song.
                if served > 0, playback.duration >= 90,
                   served <= 60, served < playback.duration * 0.75 {
                    continue
                }
                let text = PlatformJSON.string(data["audioHttpsUrl"])
                    ?? PlatformJSON.string(data["audioUrl"])
                if let text, let url = URL(string: text), url.host != nil {
                    return url
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: Lyrics

    func lyrics(for lyricsRequest: CatalogLyricsRequest) async throws -> SourceLyrics {
        let musicID = lyricsRequest.playbackID.split(separator: "|").first.map(String.init)
            ?? lyricsRequest.playbackID
        let inner = "type=lyric&req=2&lrcx=1&rid=\(musicID)&songname=&artist=&corp=kuwo&fromchannel=bodian"
        let encoded = Data(inner.utf8).base64EncodedString()
        let json = try await request(
            origin: "https://mlyric.kuwo.cn",
            path: "/mobi.s",
            query: [("f", "bodian"), ("q", encoded)],
            anonymous: true
        )
        guard let content = PlatformJSON.string(PlatformJSON.dictionary(json["data"])?["content"]),
              let data = Data(base64Encoded: content),
              let raw = String(data: data, encoding: .utf8) else {
            throw MusicServiceError.lyricsUnavailable
        }
        // Flatten word-by-word tags; keep the first line per timestamp.
        var seenTimestamps = Set<String>()
        var lines: [String] = []
        for line in raw.split(separator: "\n") {
            let text = String(line)
            guard text.hasPrefix("["),
                  let close = text.firstIndex(of: "]") else { continue }
            let stamp = String(text[...close])
            let innerStamp = stamp.dropFirst().dropLast()
            guard innerStamp.first?.isNumber == true,
                  seenTimestamps.insert(stamp).inserted else { continue }
            let cleaned = text.replacingOccurrences(
                of: "<-?[0-9]+,-?[0-9]+>", with: "", options: NSString.CompareOptions.regularExpression
            )
            lines.append(cleaned)
        }
        guard !lines.isEmpty else { throw MusicServiceError.lyricsUnavailable }
        return SourceLyrics(
            original: lines.joined(separator: "\n"),
            translated: nil, provenance: .official
        )
    }

    // MARK: Request plumbing

    private func request(
        origin: String = "https://bd-api.kuwo.cn",
        path: String,
        query: [(String, String)] = [],
        signed: Bool = false,
        anonymous: Bool = false,
        jsonBody: [String: Any]? = nil
    ) async throws -> [String: Any] {
        await loadCredentialIfNeeded()
        var items = query
        items.append(("uid", anonymous ? "-1" : (userid ?? "-1")))
        items.append(("token", anonymous ? "" : (token ?? "")))
        var bodyText = ""
        var bodyData: Data?
        if let jsonBody {
            bodyData = try JSONSerialization.data(
                withJSONObject: jsonBody, options: [.sortedKeys]
            )
            bodyText = String(decoding: bodyData!, as: UTF8.self)
        }
        if signed {
            items.append(("timestamp", String(Int(Date.now.timeIntervalSince1970 * 1000))))
            let encoded = Self.formEncode(items)
            items.append(("sign", Self.sign(path: path, encodedQuery: encoded, body: bodyText)))
        }
        let urlString = origin + path + "?" + Self.formEncode(items)
        guard let url = URL(string: urlString) else {
            throw MusicServiceError.invalidResponse
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = jsonBody != nil ? "POST" : "GET"
        urlRequest.httpBody = bodyData
        urlRequest.setValue("Dart/3.3 (dart:io)", forHTTPHeaderField: "User-Agent")
        urlRequest.setValue("win", forHTTPHeaderField: "plat")
        urlRequest.setValue("W1", forHTTPHeaderField: "channel")
        urlRequest.setValue("1.1.7", forHTTPHeaderField: "ver")
        urlRequest.setValue("13", forHTTPHeaderField: "svrver")
        urlRequest.setValue("application/json", forHTTPHeaderField: "api-ver")
        urlRequest.setValue("Windows", forHTTPHeaderField: "brand")
        urlRequest.setValue("wifi", forHTTPHeaderField: "net")
        urlRequest.setValue(deviceID, forHTTPHeaderField: "devid")
        urlRequest.setValue(deviceID, forHTTPHeaderField: "qimei36")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !anonymous, let userid, let token {
            urlRequest.setValue(userid, forHTTPHeaderField: "uid")
            urlRequest.setValue(token, forHTTPHeaderField: "token")
        }
        let json = try await PlatformHTTP.jsonObject(session, urlRequest)
        let code = PlatformJSON.int(json["code"]) ?? -1
        switch code {
        case 200:
            return json
        case 11012:
            credential = nil
            try? await KeychainSessionStore.shared.delete(for: .bodian)
            throw MusicServiceError.loginExpired
        case 407:
            throw MusicServiceError.requestFailed(
                PlatformJSON.string(json["msg"]) ?? PlatformJSON.string(json["message"])
                    ?? "由于版权保护，该资源仅限中国大陆地区使用"
            )
        default:
            throw MusicServiceError.requestFailed("波点请求失败（\(code)）")
        }
    }

    private static func formEncode(_ items: [(String, String)]) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._"
        )
        func encode(_ value: String) -> String {
            value.split(separator: " ", omittingEmptySubsequences: false)
                .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
                .joined(separator: "+")
        }
        return items.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }

    private static func sign(path: String, encodedQuery: String, body: String) -> String {
        let alphanumerics = encodedQuery.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        var seed = "kuwotest" + String(alphanumerics.sorted())
        if !body.isEmpty {
            seed += PlatformCrypto.md5Hex(body + "kuwotest")
        }
        return PlatformCrypto.md5Hex(seed + path)
    }

    // MARK: Mapping

    private func mapTracks(_ rows: [[String: Any]]) -> [MusicTrackSnapshot] {
        var seen = Set<String>()
        return rows.compactMap(mapTrack).filter { seen.insert($0.id).inserted }
    }

    private func mapTrack(_ row: [String: Any]) -> MusicTrackSnapshot? {
        guard let id = PlatformJSON.string(row["id"]),
              id.allSatisfy(\.isNumber), id != "0" else { return nil }
        guard let title = PlatformJSON.string(row["songName"])
            ?? PlatformJSON.string(row["name"]) else { return nil }
        let artistNames = PlatformJSON.dictionaries(row["artists"])
            .compactMap { PlatformJSON.string($0["name"]) }
        let artist = artistNames.isEmpty
            ? PlatformJSON.string(row["artist"])
            : artistNames.joined(separator: " / ")
        let album = PlatformJSON.dictionary(row["album"])
            .flatMap { PlatformJSON.string($0["name"]) }
            ?? PlatformJSON.string(row["album"]) ?? ""
        var cover = PlatformJSON.string(row["albumPic"]) ?? PlatformJSON.string(row["pic"])
        if let value = cover, value.hasPrefix("http://"),
           let host = URL(string: value)?.host,
           host.split(separator: ".").count == 3, host.hasSuffix(".kuwo.cn") {
            cover = "https://" + value.dropFirst("http://".count)
        }
        var duration = PlatformJSON.double(row["duration"]) ?? 0
        if duration > 20000 { duration /= 1000 }
        let freeSign = PlatformJSON.string(row["freeSign"])
            ?? PlatformJSON.string(row["fsig"]) ?? ""
        return MusicTrackSnapshot(
            source: .bodian,
            catalogID: id,
            playbackID: "\(id)|\(freeSign)",
            title: title,
            artists: artist.map { [$0] } ?? [],
            album: album,
            pictureID: cover,
            lyricID: id,
            duration: duration
        )
    }
}
