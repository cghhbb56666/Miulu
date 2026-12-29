import Foundation

/// Kugou Music: QR login, search, private roaming, daily recommendations,
/// highest-quality-first playback and lyrics.
///
/// Two client identities coexist (mixing them gets rejected or preview-only):
/// concept edition (appid 3116) for login/playback, standard edition
/// (appid 1005) for search/roaming/daily.
actor KugouMusicService: MusicSourceService, MusicHomeRecommendationService {
    static let shared = KugouMusicService()

    nonisolated let source: CatalogSource = .kugou
    nonisolated let supportedLoginMethods: [MusicLoginMethod] = [.serviceApp]

    private static let androidSignKey = "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA"
    private static let upstreamSignSalt = "OIlwieks28dk2k092lksi2UIkp"
    private static let webSignKey = "NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt"
    private static let androidUA = "Android15-1070-11440-46-0-DiscoveryDRADProtocol-wifi"
    private static let playbackUA = "Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi"
    private static let browserUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"

    private let session = PlatformHTTP.makeSession()
    private var credential: [String: String]?
    private var didLoadCredential = false

    // MARK: Device identity (persisted, generated once)

    private var device: [String: String] {
        get {
            if let stored = UserDefaults.standard.dictionary(forKey: "miulu.kugou.device.v1") as? [String: String],
               stored["guid"] != nil {
                return stored
            }
            let guid = UUID().uuidString
            let created = [
                "guid": guid,
                "mid": Self.calculateMid(seed: guid),
                "mac": PlatformCrypto.randomString(length: 12, alphabet: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
                "dev": PlatformCrypto.randomString(length: 16, alphabet: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
            ]
            UserDefaults.standard.set(created, forKey: "miulu.kugou.device.v1")
            return created
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "miulu.kugou.device.v1")
        }
    }

    private var mid: String { device["mid"] ?? Self.calculateMid(seed: "miulu-kugou") }
    private var dfid: String { device["dfid"] ?? "-" }

    private static func calculateMid(seed: String) -> String {
        let hex = PlatformCrypto.md5Hex(seed)
        if let value = UInt64(hex.prefix(15), radix: 16) {
            return String(value)
        }
        return hex
    }

    // MARK: Credential

    private func loadCredentialIfNeeded() async {
        guard !didLoadCredential else { return }
        didLoadCredential = true
        credential = try? await KeychainSessionStore.shared.load(for: .kugou)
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
    private var vipType: Int { Int(credential?["vipType"] ?? "") ?? 0 }

    private var cookieHeader: String? {
        var parts: [String] = []
        if let userid { parts.append("userid=\(userid)") }
        if let token { parts.append("token=\(token)") }
        parts.append("KUGOU_API_MID=\(mid)")
        parts.append("dfid=\(dfid)")
        if vipType > 0 {
            parts.append("vipType=\(vipType)")
            parts.append("viptype=\(vipType)")
        }
        return parts.joined(separator: "; ")
    }

    // MARK: Account

    func restoreAccount() async -> MusicSourceAccount? {
        await loadCredentialIfNeeded()
        guard isLoggedIn, let userid else { return nil }
        return MusicSourceAccount(
            source: .kugou,
            userID: userid,
            nickname: credential?["nickname"] ?? "酷狗用户",
            avatarURL: credential?["avatar"]
        )
    }

    func beginQRCodeLogin(method: MusicLoginMethod) async throws -> MusicLoginTicket {
        await loadCredentialIfNeeded()
        let params: [(String, String)] = [
            ("appid", "1001"), ("type", "1"), ("plat", "4"), ("srcappid", "2919"),
            ("qrcode_txt", "https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=3116&"),
        ]
        let json = try await gatewayRequest(
            base: "https://login-user.kugou.com/v2/qrcode",
            business: params,
            signSalt: Self.webSignKey,
            userAgent: Self.browserUA,
            router: "login-user.kugou.com"
        )
        guard let key = PlatformJSON.deepString(json, keys: ["qrcode", "key"]) else {
            throw MusicServiceError.invalidResponse
        }
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
        return MusicLoginTicket(
            source: .kugou,
            method: method,
            token: key,
            qrCode: .text("https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=\(encoded)")
        )
    }

    func pollQRCodeLogin(_ ticket: MusicLoginTicket) async throws -> MusicLoginState {
        let params: [(String, String)] = [
            ("plat", "4"), ("appid", "3116"), ("srcappid", "2919"),
            ("qrcode", ticket.token),
        ]
        let json = try await gatewayRequest(
            base: "https://login-user.kugou.com/v2/get_userinfo_qrcode",
            business: params,
            signSalt: Self.webSignKey,
            userAgent: Self.browserUA,
            router: "login-user.kugou.com"
        )
        let foundToken = PlatformJSON.deepString(json, keys: ["token", "user_token", "access_token"])
        let foundUserid = PlatformJSON.deepString(json, keys: ["userid", "user_id", "uid", "kugooid", "kugouid"])?
            .filter(\.isNumber)
        if let foundToken, let foundUserid, !foundUserid.isEmpty {
            var session: [String: String] = ["userid": foundUserid, "token": foundToken]
            if let nickname = PlatformJSON.deepString(json, keys: ["nickname", "nick", "username", "user_name", "uname"]) {
                session["nickname"] = nickname.removingPercentEncoding ?? nickname
            }
            if let avatar = PlatformJSON.deepString(json, keys: ["avatar", "pic", "img", "headpic", "user_pic", "userpic"]) {
                session["avatar"] = avatar
            }
            if let vip = PlatformJSON.int(PlatformJSON.deepValue(json, keys: ["vip_type", "vipType", "viptype", "isvip", "is_vip", "vip"])) {
                session["vipType"] = String(vip)
            }
            credential = session
            didLoadCredential = true
            try? await KeychainSessionStore.shared.save(session, for: .kugou)
            return .authenticated(MusicSourceAccount(
                source: .kugou,
                userID: foundUserid,
                nickname: session["nickname"] ?? "酷狗用户",
                avatarURL: session["avatar"]
            ))
        }
        switch PlatformJSON.int(PlatformJSON.deepValue(json, keys: ["status"])) {
        case 2:
            return .scanned(nickname: nil)
        case 3:
            return .expired
        default:
            return .waiting
        }
    }

    func logout() async {
        credential = nil
        try? await KeychainSessionStore.shared.delete(for: .kugou)
    }

    // MARK: Search

    func search(_ query: String, page: Int, limit: Int) async throws -> [MusicTrackSnapshot] {
        await loadCredentialIfNeeded()
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        let target = max(limit, 1)
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        var currentPage = max(page, 1)
        // The standard-edition search often returns only 15 rows per page.
        for _ in 0..<8 {
            let json = try await upstreamRequest(
                base: "https://gateway.kugou.com/v3/search/song",
                business: [
                    ("albumhide", "0"), ("iscorrection", "1"), ("keyword", keyword),
                    ("nocollect", "0"), ("page", String(currentPage)),
                    ("pagesize", String(min(max(target, 15), 30))),
                    ("platform", "AndroidFilter"),
                ],
                router: "complexsearch.kugou.com"
            )
            let rows = PlatformJSON.deepDictionaries(json, keys: ["info", "songs", "song", "list", "data"])
            let mapped = rows.compactMap(mapTrack)
            let fresh = mapped.filter { seen.insert($0.id).inserted }
            tracks.append(contentsOf: fresh)
            if tracks.count >= target || fresh.isEmpty { break }
            currentPage += 1
        }
        if tracks.isEmpty {
            tracks = try await webSearch(keyword, limit: target)
        }
        return Array(tracks.prefix(target))
    }

    private func webSearch(_ keyword: String, limit: Int) async throws -> [MusicTrackSnapshot] {
        guard let url = PlatformHTTP.url(
            "https://songsearch.kugou.com/song_search_v2",
            query: [
                ("keyword", keyword), ("page", "1"),
                ("pagesize", String(min(max(limit, 1), 50))),
                ("userid", "0"), ("platform", "WebFilter"), ("filter", "2"),
                ("iscorrection", "1"), ("privilege_filter", "0"), ("area_code", "1"),
            ]
        ) else { throw MusicServiceError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let json = try await PlatformHTTP.jsonObject(session, request)
        var rows = PlatformJSON.deepDictionaries(json, keys: ["lists", "list", "data"])
        for row in rows {
            rows.append(contentsOf: PlatformJSON.dictionaries(row["Grp"]))
        }
        var seen = Set<String>()
        return rows.compactMap(mapTrack).filter { seen.insert($0.id).inserted }
    }

    // MARK: Roaming / daily

    func homeRecommendations(for account: MusicSourceAccount) async throws -> MusicHomeRecommendations {
        await loadCredentialIfNeeded()
        guard isLoggedIn else { throw MusicServiceError.loginRequired }
        async let daily = dailyTracks(limit: 30)
        let dailyResult = (try? await daily) ?? []
        let playlists = [
            MusicPlaylistSnapshot(
                source: .kugou, externalID: "roaming", title: "酷狗私人漫游",
                subtitle: "酷狗音乐", artworkURL: dailyResult.first?.pictureID,
                trackCount: 30, ownerAccountID: account.userID, kind: .mix,
                isEditable: false
            ),
            MusicPlaylistSnapshot(
                source: .kugou, externalID: "daily", title: "酷狗每日推荐",
                subtitle: "酷狗音乐", artworkURL: dailyResult.first?.pictureID,
                trackCount: dailyResult.count, ownerAccountID: account.userID,
                isEditable: false
            ),
        ]
        return MusicHomeRecommendations(playlists: playlists, tracks: dailyResult)
    }

    private func roamingTracks(target: Int) async throws -> [MusicTrackSnapshot] {
        guard isLoggedIn, let userid, let token else { throw MusicServiceError.loginRequired }
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        var last: MusicTrackSnapshot?
        for batch in 0..<10 {
            let clienttime = String(Int(Date.now.timeIntervalSince1970 * 1000))
            var body: [String: Any] = [
                "appid": "1005", "clientver": "20489",
                "clienttime": Int(clienttime) ?? 0,
                "mid": mid, "action": "play", "recommend_source_locked": 0,
                "song_pool_id": 0, "callerid": 0, "m_type": 1, "platform": "ios",
                "area_code": 1, "remain_songcnt": 0,
                "is_overplay": batch == 0 ? 0 : 1, "mode": "normal",
                "fakem": "ca981cfc583a4c37f28d2d49000013c16a0a",
                "key": PlatformCrypto.md5Hex("1005" + Self.upstreamSignSalt + "20489" + clienttime),
                "userid": Int(userid) ?? 0, "kguid": Int(userid) ?? 0, "token": token,
            ]
            if vipType > 0 { body["vip_type"] = vipType }
            if let last {
                let parts = last.playbackID.split(separator: "|", omittingEmptySubsequences: false)
                if let hash = parts.first { body["hash"] = String(hash) }
                if parts.count > 1, let songid = Int(parts[1]) { body["songid"] = songid }
                body["playtime"] = Int(last.duration)
            }
            let json = try await upstreamRequest(
                base: "https://gateway.kugou.com/v2/personal_recommend",
                business: [],
                router: "persnfm.service.kugou.com",
                jsonBody: body
            )
            let rows = PlatformJSON.deepDictionaries(
                json,
                keys: ["songs", "song", "songlist", "list", "data", "recommend",
                       "recommend_list", "recommend_song", "personal_fm", "result"]
            )
            let mapped = rows.compactMap(mapTrack)
            let fresh = mapped.filter { seen.insert($0.id).inserted }
            tracks.append(contentsOf: fresh)
            last = mapped.last ?? last
            if tracks.count >= target || fresh.isEmpty { break }
        }
        if tracks.isEmpty {
            return try await dailyTracks(limit: target)
        }
        return Array(tracks.prefix(target))
    }

    private func dailyTracks(limit: Int) async throws -> [MusicTrackSnapshot] {
        let json = try await upstreamRequest(
            base: "https://gateway.kugou.com/everyday_song_recommend",
            business: [("platform", "ios")],
            router: "everydayrec.service.kugou.com",
            method: "POST"
        )
        let rows = PlatformJSON.deepDictionaries(
            json, keys: ["songs", "songlist", "list", "data", "recommend", "recommend_list"]
        )
        var seen = Set<String>()
        return Array(rows.compactMap(mapTrack).filter { seen.insert($0.id).inserted }.prefix(limit))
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

    // MARK: Playback (highest quality first, never preview)

    func streamURL(for request: CatalogPlaybackRequest) async throws -> URL {
        await loadCredentialIfNeeded()
        let parts = request.playbackID.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let mainHash = parts.first, !mainHash.isEmpty else {
            throw MusicServiceError.streamUnavailable
        }
        // playbackID: hash|albumAudioId|albumId|hiresHash|losslessHash|exhighHash
        let albumAudioId = parts.count > 1 ? parts[1] : ""
        let albumId = parts.count > 2 ? parts[2] : ""
        // Master first (Coda parity): viper_clear on the Hi-Res hash,
        // accepted only when the server really serves that tier (not a
        // hash backup); then Hi-Res, lossless, and below. Never downgrade.
        let qualityHashes: [(quality: String, hash: String)] = [
            ("viper_clear", parts.count > 3 ? parts[3] : ""),
            ("high", parts.count > 3 ? parts[3] : ""),
            ("flac", parts.count > 4 ? parts[4] : ""),
            ("320", parts.count > 5 ? parts[5] : ""),
            ("128", mainHash),
        ]
        var fallback: URL?
        for (quality, hash) in qualityHashes where !hash.isEmpty {
            for url in await streamCandidates(
                hash: hash, quality: quality,
                albumAudioId: albumAudioId, albumId: albumId
            ) {
                if await PlatformHTTP.probePlayable(session, url, userAgent: Self.androidUA) {
                    return url
                }
                if fallback == nil { fallback = url }
            }
        }
        if let fallback { return fallback }
        throw MusicServiceError.streamUnavailable
    }

    private func streamCandidates(
        hash: String, quality: String, albumAudioId: String, albumId: String
    ) async -> [URL] {
        var urls: [URL] = []
        // Concept edition first (paid/master), then standard, then tracker.
        let appids = isLoggedIn ? ["3116", "1005"] : ["1005"]
        for appid in appids {
            if let candidate = try? await v5Candidate(
                hash: hash, quality: quality, appid: appid,
                albumAudioId: albumAudioId, albumId: albumId
            ) {
                // viper_clear counts as master only when not served as a
                // lower-tier hash backup and the file is lossless-grade.
                if quality == "viper_clear",
                   candidate.isHashBackup || !candidate.isLosslessGrade {
                    continue
                }
                urls.append(candidate.url)
            }
        }
        // Tracker cannot serve the master tier; skip it there so a lower
        // stream never wins over the Hi-Res attempt that follows.
        if quality != "viper_clear",
           let url = try? await trackerURL(hash: hash, albumAudioId: albumAudioId, albumId: albumId) {
            urls.append(url)
        }
        return urls
    }

    private struct V5Candidate {
        let url: URL
        let isHashBackup: Bool
        let isLosslessGrade: Bool
    }

    private func v5Candidate(
        hash: String, quality: String, appid: String,
        albumAudioId: String, albumId: String
    ) async throws -> V5Candidate {
        let lowerHash = hash.lowercased()
        let keySalt = appid == "3116"
            ? "185672dd44712f60bb1736df5a377e82"
            : "57ae12eb6890223e355ccfcb74edf70d"
        let signSalt = appid == "3116" ? Self.androidSignKey : Self.upstreamSignSalt
        var params: [(String, String)] = [
            ("mid", mid), ("dfid", dfid), ("uuid", "-"),
            ("clienttime", String(Int(Date.now.timeIntervalSince1970))),
            ("appid", appid),
            ("album_id", albumId.isEmpty ? "0" : albumId),
            ("area_code", "1"), ("hash", lowerHash), ("ssa_flag", "is_fromtrack"),
            ("version", "11430"), ("quality", quality), ("IsFreePart", "0"),
            ("behavior", "play"),
            ("pid", appid == "3116" ? "411" : "2"),
            ("pidversion", "3001"), ("cmd", "26"),
            ("page_id", appid == "3116" ? "967177915" : "151369488"),
            ("ppage_id", appid == "3116"
                ? "356753938,823673182,967485191"
                : "463467626,350369493,788954147"),
            ("cdnBackup", "1"), ("module", ""), ("clientver", "11430"),
            ("album_audio_id", albumAudioId.isEmpty ? "0" : albumAudioId),
        ]
        if isLoggedIn, let userid, let token {
            params.append(("userid", userid))
            params.append(("token", token))
        }
        let key = PlatformCrypto.md5Hex(
            lowerHash + keySalt + appid + mid + (userid ?? "0")
        )
        params.append(("key", key))
        params.append(("signature", Self.signature(params: params, salt: signSalt, bodyJSON: "")))
        guard let url = PlatformHTTP.url("https://gateway.kugou.com/v5/url", query: params) else {
            throw MusicServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(Self.androidUA, forHTTPHeaderField: "User-Agent")
        request.setValue("trackercdn.kugou.com", forHTTPHeaderField: "x-router")
        request.setValue(mid, forHTTPHeaderField: "mid")
        request.setValue(dfid, forHTTPHeaderField: "dfid")
        request.setValue("1", forHTTPHeaderField: "kg-rc")
        request.setValue("5d816a0", forHTTPHeaderField: "kg-thash")
        let json = try await PlatformHTTP.jsonObject(session, request)
        let layer = PlatformJSON.dictionary(json["data"]) ?? json
        let ext = (PlatformJSON.string(layer["extName"])
            ?? PlatformJSON.string(layer["extname"])
            ?? PlatformJSON.string(layer["format"]) ?? "").lowercased()
        let bitrate = PlatformJSON.double(
            layer["bitRate"] ?? layer["bitrate"] ?? layer["bit_rate"]
        ) ?? 0
        let losslessExts: Set<String> = ["flac", "ape", "wav", "m4a", "alac", "dsf", "dff"]
        return V5Candidate(
            url: try Self.playURL(from: json),
            isHashBackup: (PlatformJSON.int(layer["is_hash_backup"]) ?? 0) == 1,
            isLosslessGrade: losslessExts.contains(ext) || bitrate > 320_000
        )
    }

    private func trackerURL(hash: String, albumAudioId: String, albumId: String) async throws -> URL {
        let upperHash = hash.uppercased()
        var params: [(String, String)] = [
            ("cmd", "26"), ("hash", upperHash), ("behavior", "play"),
            ("appid", "3116"), ("pid", "2"), ("mid", mid),
            ("userid", userid ?? "0"), ("version", "11440"),
            ("vipType", String(vipType > 0 ? vipType : (isLoggedIn ? 1 : 0))),
            ("token", token ?? "0"),
            ("key", PlatformCrypto.md5Hex(upperHash + "kgcloudv2" + "3116" + mid + (userid ?? "0"))),
        ]
        if !albumAudioId.isEmpty { params.append(("album_audio_id", albumAudioId)) }
        if !albumId.isEmpty { params.append(("album_id", albumId)) }
        guard let url = PlatformHTTP.url("https://trackercdn.kugou.com/i/v2/", query: params) else {
            throw MusicServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(Self.androidUA, forHTTPHeaderField: "User-Agent")
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let json = try await PlatformHTTP.jsonObject(session, request)
        return try Self.playURL(from: json)
    }

    private static func playURL(from json: [String: Any]) throws -> URL {
        let layer = PlatformJSON.dictionary(json["data"]) ?? json
        for key in ["play_url", "url", "src", "play_backup_url", "backup_url"] {
            if let text = PlatformJSON.string(layer[key]),
               let url = URL(string: text), url.host != nil,
               url.scheme == "http" || url.scheme == "https" {
                return url
            }
            if let list = PlatformJSON.array(layer[key]),
               let text = list.compactMap({ PlatformJSON.string($0) }).first,
               let url = URL(string: text), url.host != nil {
                return url
            }
        }
        throw MusicServiceError.streamUnavailable
    }

    // MARK: Lyrics

    func lyrics(for request: CatalogLyricsRequest) async throws -> SourceLyrics {
        let hash = request.playbackID.split(separator: "|").first.map(String.init) ?? request.playbackID
        let durationMs = String(Int(request.duration * 1000))
        guard let searchURL = PlatformHTTP.url(
            "https://lyrics.kugou.com/search",
            query: [
                ("ver", "1"), ("man", "yes"), ("client", "pc"),
                ("keyword", request.title), ("hash", hash),
                ("timelength", durationMs), ("duration", durationMs), ("lrctxt", "1"),
            ]
        ) else { throw MusicServiceError.lyricsUnavailable }
        var searchRequest = URLRequest(url: searchURL)
        searchRequest.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let searchJSON = try await PlatformHTTP.jsonObject(session, searchRequest)
        guard let candidate = PlatformJSON.dictionaries(searchJSON["candidates"]).first,
              let id = PlatformJSON.string(candidate["id"]),
              let accesskey = PlatformJSON.string(candidate["accesskey"]) else {
            throw MusicServiceError.lyricsUnavailable
        }
        guard let downloadURL = PlatformHTTP.url(
            "https://lyrics.kugou.com/download",
            query: [
                ("ver", "1"), ("client", "pc"), ("id", id),
                ("accesskey", accesskey), ("fmt", "lrc"), ("charset", "utf8"),
            ]
        ) else { throw MusicServiceError.lyricsUnavailable }
        var downloadRequest = URLRequest(url: downloadURL)
        downloadRequest.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let downloadJSON = try await PlatformHTTP.jsonObject(session, downloadRequest)
        guard let content = PlatformJSON.string(downloadJSON["content"]),
              let data = Data(base64Encoded: content.replacingOccurrences(of: "\n", with: "")),
              let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw MusicServiceError.lyricsUnavailable
        }
        return SourceLyrics(original: text, translated: nil, provenance: .official)
    }

    // MARK: Request plumbing

    private static func signature(
        params: [(String, String)], salt: String, bodyJSON: String
    ) -> String {
        let body = params
            .filter { $0.0 != "signature" }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }
            .joined()
        return PlatformCrypto.md5Hex(salt + body + bodyJSON + salt)
    }

    private func gatewayRequest(
        base: String,
        business: [(String, String)],
        signSalt: String,
        userAgent: String,
        router: String
    ) async throws -> [String: Any] {
        var params: [(String, String)] = [
            ("dfid", dfid), ("mid", mid), ("uuid", "-"),
            ("appid", "3116"), ("clientver", "11440"),
            ("clienttime", String(Int(Date.now.timeIntervalSince1970))),
        ]
        if isLoggedIn, let userid, let token {
            params.append(("token", token))
            params.append(("userid", userid))
        }
        for item in business {
            params.removeAll { $0.0 == item.0 }
            params.append(item)
        }
        params.append(("signature", Self.signature(params: params, salt: signSalt, bodyJSON: "")))
        guard let url = PlatformHTTP.url(base, query: params) else {
            throw MusicServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(router, forHTTPHeaderField: "x-router")
        request.setValue("1", forHTTPHeaderField: "kg-rc")
        request.setValue("5d816a0", forHTTPHeaderField: "kg-thash")
        request.setValue("1", forHTTPHeaderField: "kg-rec")
        request.setValue("B9EDA08A64250DEFFBCADDEE00F8F25F", forHTTPHeaderField: "kg-rf")
        request.setValue(dfid, forHTTPHeaderField: "dfid")
        request.setValue(mid, forHTTPHeaderField: "mid")
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        return try await PlatformHTTP.jsonObject(session, request)
    }

    private func upstreamRequest(
        base: String,
        business: [(String, String)],
        router: String,
        method: String = "GET",
        jsonBody: [String: Any]? = nil
    ) async throws -> [String: Any] {
        var params: [(String, String)] = [
            ("dfid", dfid), ("mid", mid), ("uuid", "-"),
            ("appid", "1005"), ("clientver", "20489"),
            ("clienttime", String(Int(Date.now.timeIntervalSince1970))),
        ]
        if isLoggedIn, let userid, let token {
            params.append(("token", token))
            params.append(("userid", userid))
        }
        for item in business {
            params.removeAll { $0.0 == item.0 }
            params.append(item)
        }
        var bodyData: Data?
        var bodyJSON = ""
        if let jsonBody {
            bodyData = try JSONSerialization.data(withJSONObject: jsonBody)
            bodyJSON = String(decoding: bodyData!, as: UTF8.self)
        }
        params.append((
            "signature",
            Self.signature(params: params, salt: Self.upstreamSignSalt, bodyJSON: bodyJSON)
        ))
        guard let url = PlatformHTTP.url(base, query: params) else {
            throw MusicServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = jsonBody != nil ? "POST" : method
        request.httpBody = bodyData
        request.setValue(Self.androidUA, forHTTPHeaderField: "User-Agent")
        request.setValue(router, forHTTPHeaderField: "x-router")
        request.setValue("1", forHTTPHeaderField: "kg-rc")
        request.setValue("5d816a0", forHTTPHeaderField: "kg-thash")
        request.setValue("1", forHTTPHeaderField: "kg-rec")
        request.setValue("B9EDA08A64250DEFFBCADDEE00F8F25F", forHTTPHeaderField: "kg-rf")
        request.setValue(dfid, forHTTPHeaderField: "dfid")
        request.setValue(mid, forHTTPHeaderField: "mid")
        if bodyData != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        return try await PlatformHTTP.jsonObject(session, request)
    }

    // MARK: Mapping

    private func mapTrack(_ row: [String: Any]) -> MusicTrackSnapshot? {
        let transParam = PlatformJSON.dictionary(row["trans_param"]) ?? [:]
        func hashValue(_ keys: [String], transKeys: [String] = []) -> String? {
            PlatformJSON.firstString(row, keys)
                ?? PlatformJSON.firstString(transParam, transKeys)
        }
        let hiresHash = hashValue(
            ["hrhash", "high_hash", "hash_high", "ResFileHash", "HiResHash"],
            transKeys: ["high_hash"]
        )
        let losslessHash = hashValue(
            ["sqhash", "SQFileHash", "flac_hash", "SQHash"],
            transKeys: ["sqhash"]
        )
        let exhighHash = hashValue(
            ["320hash", "HQFileHash", "HQHash"],
            transKeys: ["ogg_320_hash"]
        )
        let mainHash = hashValue(["hash", "Hash", "file_hash", "FileHash", "audio_hash"])
            ?? exhighHash ?? losslessHash
        guard let mainHash else { return nil }
        let albumAudioId = PlatformJSON.firstString(row, [
            "AlbumAudioID", "MixSongID", "album_audio_id", "albumAudioId",
            "audio_id", "audioid", "mixsongid", "songid", "id",
        ]) ?? ""
        let albumId = PlatformJSON.firstString(row, ["AlbumID", "album_id", "albumid", "albumId"]) ?? ""
        var title = PlatformJSON.firstString(row, [
            "SongName", "songname", "song_name", "name", "title",
        ])
        var artist = PlatformJSON.firstString(row, [
            "SingerName", "singername", "singer_name", "author_name", "singer", "artist",
        ])
        if artist == nil {
            let authors = PlatformJSON.dictionaries(row["authors"])
                .compactMap { PlatformJSON.firstString($0, ["author_name", "name"]) }
            if !authors.isEmpty { artist = authors.joined(separator: " / ") }
        }
        if title == nil, let fileName = PlatformJSON.firstString(row, ["FileName", "filename"]) {
            if let range = fileName.range(of: " - ") {
                if artist == nil { artist = String(fileName[..<range.lowerBound]) }
                title = String(fileName[range.upperBound...])
            } else {
                title = fileName
            }
        }
        guard let title, !title.isEmpty else { return nil }
        let album = PlatformJSON.firstString(row, ["AlbumName", "album_name", "albumname", "album"])
            ?? PlatformJSON.string(PlatformJSON.dictionary(row["albuminfo"])?["name"])
            ?? ""
        var cover = PlatformJSON.firstString(row, [
            "Image", "ImageUrl", "AlbumImg", "album_sizable_cover",
            "pic", "img", "image", "cover", "sizable_cover",
        ]) ?? PlatformJSON.string(transParam["union_cover"])
        if let value = cover {
            var fixed = value.replacingOccurrences(of: "{size}", with: "300")
            if fixed.hasPrefix("//") { fixed = "https:" + fixed }
            cover = fixed
        }
        var duration = PlatformJSON.double(
            row["Duration"] ?? row["duration"] ?? row["timeLen"]
                ?? row["timelength"] ?? row["time_length"] ?? row["timelen"] ?? row["interval"]
        ) ?? 0
        if duration > 1000 { duration /= 1000 }
        let playbackID = [
            mainHash, albumAudioId, albumId,
            hiresHash ?? "", losslessHash ?? "", exhighHash ?? "",
        ].joined(separator: "|")
        return MusicTrackSnapshot(
            source: .kugou,
            catalogID: albumAudioId.isEmpty ? mainHash : albumAudioId,
            playbackID: playbackID,
            title: title,
            artists: artist.map { [$0] } ?? [],
            album: album,
            pictureID: cover,
            lyricID: mainHash,
            duration: duration
        )
    }
}
