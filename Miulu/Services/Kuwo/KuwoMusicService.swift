import Foundation

/// Kuwo Music: QR login (server-rendered code image), search, chart-based
/// daily recommendations, hot-word roaming, highest-quality-first playback
/// and lyrics. Web endpoints need a `Secret` header derived from the
/// `Hm_Iuvt_*` cookie; account endpoints use userid + sid.
actor KuwoMusicService: MusicSourceService, MusicHomeRecommendationService {
    static let shared = KuwoMusicService()

    nonisolated let source: CatalogSource = .kuwo
    nonisolated let supportedLoginMethods: [MusicLoginMethod] = [.serviceApp]

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    private static let fallbackHMKey = "Hm_Iuvt_cdb524f42f23cer9b268564v7y735ewrq2324"
    private static let fallbackHMValue = "T3WtFh7AT3ZMkFrrhEGe8iRhA85SdM8b"

    private let session = PlatformHTTP.makeSession()
    private var credential: [String: String]?
    private var didLoadCredential = false
    private var hmKey: String?
    private var hmValue: String?

    private func loadCredentialIfNeeded() async {
        guard !didLoadCredential else { return }
        didLoadCredential = true
        credential = try? await KeychainSessionStore.shared.load(for: .kuwo)
    }

    private var userid: String? {
        guard let value = credential?["userid"], !value.isEmpty else { return nil }
        return value
    }

    private var sid: String? {
        let value = credential?["sid"] ?? credential?["websid"]
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private var isLoggedIn: Bool { userid != nil && sid != nil }

    // MARK: Account

    func restoreAccount() async -> MusicSourceAccount? {
        await loadCredentialIfNeeded()
        guard isLoggedIn, let userid else { return nil }
        return MusicSourceAccount(
            source: .kuwo,
            userID: userid,
            nickname: credential?["nickname"] ?? "酷我用户",
            avatarURL: credential?["avatar"]
        )
    }

    func beginQRCodeLogin(method: MusicLoginMethod) async throws -> MusicLoginTicket {
        guard let tokenURL = PlatformHTTP.url(
            "https://i.kuwo.cn/qrlogin/token",
            query: [
                ("devId", "0"), ("devName", "PC"), ("src", "mbox"),
                ("from", "pc"), ("devType", "PC"), ("devResolution", "1024*768"),
            ]
        ) else { throw MusicServiceError.invalidResponse }
        var tokenRequest = URLRequest(url: tokenURL)
        tokenRequest.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        tokenRequest.setValue("https://h5app.kuwo.cn/", forHTTPHeaderField: "Referer")
        let json = try await PlatformHTTP.jsonObject(session, tokenRequest)
        guard PlatformJSON.int(json["ret"]) == 0,
              let token = PlatformJSON.string(json["token"]) else {
            throw MusicServiceError.invalidResponse
        }
        guard let imageURL = URL(string: "https://i.kuwo.cn/qrlogin/qrcode/unionPC/\(token)") else {
            throw MusicServiceError.invalidResponse
        }
        var imageRequest = URLRequest(url: imageURL)
        imageRequest.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        imageRequest.setValue("https://h5app.kuwo.cn/", forHTTPHeaderField: "Referer")
        let (data, _) = try await session.data(for: imageRequest)
        guard !data.isEmpty else { throw MusicServiceError.invalidResponse }
        return MusicLoginTicket(
            source: .kuwo, method: method, token: token, qrCode: .imageData(data)
        )
    }

    func pollQRCodeLogin(_ ticket: MusicLoginTicket) async throws -> MusicLoginState {
        guard let url = URL(string: "https://i.kuwo.cn/qrlogin/check/\(ticket.token)") else {
            throw MusicServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://h5app.kuwo.cn/", forHTTPHeaderField: "Referer")
        let json = try await PlatformHTTP.jsonObject(session, request)
        let payload = PlatformJSON.dictionary(json["data"]) ?? json
        let ret = PlatformJSON.int(json["ret"]) ?? PlatformJSON.int(payload["ret"]) ?? -999
        if ret == 0 {
            let uid = PlatformJSON.string(payload["uid"]) ?? PlatformJSON.string(payload["userid"])
            let sessionID = PlatformJSON.string(payload["sid"])
            if let uid, let sessionID {
                var session: [String: String] = ["userid": uid, "sid": sessionID]
                if let nickname = PlatformJSON.firstString(payload, ["uname", "nickname", "name"]) {
                    session["nickname"] = nickname
                }
                if var avatar = PlatformJSON.firstString(payload, ["pic", "avatar", "headPic"]) {
                    if avatar.hasPrefix("http://") {
                        avatar = "https://" + avatar.dropFirst("http://".count)
                    }
                    session["avatar"] = avatar
                }
                credential = session
                didLoadCredential = true
                try? await KeychainSessionStore.shared.save(session, for: .kuwo)
                return .authenticated(MusicSourceAccount(
                    source: .kuwo, userID: uid,
                    nickname: session["nickname"] ?? "酷我用户",
                    avatarURL: session["avatar"]
                ))
            }
            return .scanned(nickname: nil)
        }
        switch ret {
        case 1001:
            return .waiting
        case 1002:
            return .scanned(nickname: nil)
        case 1003, 1004, -1:
            return .expired
        default:
            throw MusicServiceError.requestFailed(
                PlatformJSON.string(json["msg"]) ?? "酷我登录失败（\(ret)）"
            )
        }
    }

    func logout() async {
        credential = nil
        try? await KeychainSessionStore.shared.delete(for: .kuwo)
    }

    // MARK: Search

    func search(_ query: String, page: Int, limit: Int) async throws -> [MusicTrackSnapshot] {
        await loadCredentialIfNeeded()
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        guard let url = PlatformHTTP.url(
            "https://search.kuwo.cn/r.s",
            query: [
                ("client", "kt"), ("all", keyword),
                ("pn", String(max(page - 1, 0))),
                ("rn", String(min(max(limit, 1), 60))),
                ("uid", userid ?? "794762570"),
                ("ver", "kwplayer_ar_9.2.2.1"), ("vipver", "1"),
                ("show_copyright_off", "1"), ("newver", "1"), ("ft", "music"),
                ("cluster", "0"), ("strategy", "2012"), ("rformat", "json"),
                ("encoding", "utf8"), ("vermerge", "1"), ("mobi", "1"),
                ("issubtitle", "1"),
            ]
        ) else { throw MusicServiceError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.kuwo.cn/", forHTTPHeaderField: "Referer")
        let json = try await PlatformHTTP.jsonObject(session, request)
        let rows = PlatformJSON.dictionaries(json["abslist"])
            .isEmpty ? PlatformJSON.dictionaries(json["data"])
            : PlatformJSON.dictionaries(json["abslist"])
        return mapTracks(rows)
    }

    // MARK: Daily / roaming

    func homeRecommendations(for account: MusicSourceAccount) async throws -> MusicHomeRecommendations {
        await loadCredentialIfNeeded()
        guard isLoggedIn else { throw MusicServiceError.loginRequired }
        let daily = (try? await dailyTracks(limit: 30)) ?? []
        let playlists = [
            MusicPlaylistSnapshot(
                source: .kuwo, externalID: "roaming", title: "酷我漫游",
                subtitle: "酷我音乐", artworkURL: daily.first?.pictureID,
                trackCount: 30, ownerAccountID: account.userID, kind: .mix,
                isEditable: false
            ),
            MusicPlaylistSnapshot(
                source: .kuwo, externalID: "daily", title: "酷我每日推荐",
                subtitle: "酷我音乐", artworkURL: daily.first?.pictureID,
                trackCount: daily.count, ownerAccountID: account.userID,
                isEditable: false
            ),
        ]
        return MusicHomeRecommendations(playlists: playlists, tracks: daily)
    }

    /// Kuwo has no account daily feed; merge rising/new/hot charts with a
    /// date-seeded shuffle so the batch is stable within a day.
    private func dailyTracks(limit: Int) async throws -> [MusicTrackSnapshot] {
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        for bangID in ["93", "17", "16"] {
            guard let json = try? await webAPI(
                path: "/api/www/bang/bang/musicList",
                query: [("bangId", bangID), ("pn", "1"), ("rn", "20")],
                referer: "https://www.kuwo.cn/rankList"
            ) else { continue }
            let data = PlatformJSON.dictionary(json["data"]) ?? [:]
            let rows = PlatformJSON.dictionaries(data["musicList"])
                .isEmpty ? PlatformJSON.dictionaries(data["list"])
                : PlatformJSON.dictionaries(data["musicList"])
            for track in mapTracks(rows) where seen.insert(track.id).inserted {
                tracks.append(track)
            }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        var state = Int(formatter.string(from: Date.now)) ?? 1
        func nextRandom() -> Int {
            state = (state * 1103515245 + 12345) % 2147483648
            return state
        }
        if tracks.count > 1 {
            for index in stride(from: tracks.count - 1, through: 1, by: -1) {
                tracks.swapAt(index, nextRandom() % (index + 1))
            }
        }
        return Array(tracks.prefix(limit))
    }

    private func roamingTracks(target: Int) async throws -> [MusicTrackSnapshot] {
        var words: [String] = []
        if let url = PlatformHTTP.url(
            "https://hotword.kuwo.cn/hotword.s",
            query: [
                ("prod", "kwplayer_ar_9.3.0.1"), ("corp", "kuwo"), ("newver", "2"),
                ("vipver", "9.3.0.1"), ("source", "kwplayer_ar_9.3.0.1_40.apk"),
                ("p2p", "1"), ("notrace", "0"), ("uid", "0"), ("plat", "kwplayer_ar"),
                ("rformat", "json"), ("encoding", "utf8"), ("tabid", "1"),
            ]
        ) {
            var request = URLRequest(url: url)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            if let json = try? await PlatformHTTP.jsonObject(session, request) {
                words = PlatformJSON.dictionaries(json["tagvalue"])
                    .compactMap { PlatformJSON.string($0["key"]) }
            }
        }
        if words.isEmpty { words = ["热门", "抖音热歌", "新歌"] }
        var tracks: [MusicTrackSnapshot] = []
        var seen = Set<String>()
        for word in words.shuffled().prefix(3) {
            let found = (try? await search(word, page: 1, limit: 15)) ?? []
            for track in found where seen.insert(track.id).inserted {
                tracks.append(track)
            }
            if tracks.count >= target { break }
        }
        return Array(tracks.shuffled().prefix(target))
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

    // MARK: Playback (highest quality first, no silent downgrade to preview)

    func streamURL(for request: CatalogPlaybackRequest) async throws -> URL {
        await loadCredentialIfNeeded()
        let rid = request.playbackID
        guard !rid.isEmpty else { throw MusicServiceError.streamUnavailable }
        // (br, format, needsFlacSuffix)
        let tiers: [(String, String, Bool)] = [
            ("2000kflac", "mp3", true),
            ("flac", "flac", true),
            ("320kmp3", "mp3", false),
            ("192kmp3", "mp3", false),
            ("128kmp3", "mp3", false),
        ]
        if isLoggedIn {
            for (br, format, needsFlac) in tiers {
                if let url = try? await antiURL(rid: rid, br: br, format: format) {
                    if needsFlac {
                        let path = url.path.lowercased()
                        guard path.hasSuffix(".flac") || path.hasSuffix(".mflac") else {
                            continue
                        }
                    }
                    if await PlatformHTTP.probePlayable(session, url, userAgent: Self.userAgent) {
                        return url
                    }
                }
            }
        }
        // Standard tier via the web playUrl endpoint (works logged out too).
        if let url = try? await webPlayURL(rid: rid),
           await PlatformHTTP.probePlayable(session, url, userAgent: Self.userAgent) {
            return url
        }
        if let url = try? await antiURL(rid: rid, br: "128kmp3", format: "mp3") {
            return url
        }
        throw MusicServiceError.streamUnavailable
    }

    private func antiURL(rid: String, br: String, format: String) async throws -> URL {
        var query: [(String, String)] = [
            ("type", "convert_url"), ("format", format), ("response", "url"),
            ("rid", "MUSIC_\(rid)"), ("br", br),
        ]
        if let userid, let sid {
            query.append(("user", userid))
            query.append(("sid", sid))
        }
        guard let url = PlatformHTTP.url("https://antiserver.kuwo.cn/anti.s", query: query) else {
            throw MusicServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let userid, let sid {
            request.setValue("userid=\(userid); sid=\(sid)", forHTTPHeaderField: "Cookie")
        }
        let (data, _) = try await session.data(for: request)
        var text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http://") {
            text = "https://" + text.dropFirst("http://".count)
        }
        guard text.hasPrefix("https://"), let result = URL(string: text), result.host != nil else {
            throw MusicServiceError.streamUnavailable
        }
        return result
    }

    private func webPlayURL(rid: String) async throws -> URL {
        let json = try await webAPI(
            path: "/api/v1/www/music/playUrl",
            query: [("mid", rid), ("type", "music"), ("plat", "web_www"), ("from", "")],
            referer: "https://www.kuwo.cn/play_detail/\(rid)"
        )
        guard PlatformJSON.int(json["code"]) == 200,
              let text = PlatformJSON.string(PlatformJSON.dictionary(json["data"])?["url"]),
              let url = URL(string: text) else {
            throw MusicServiceError.streamUnavailable
        }
        return url
    }

    // MARK: Lyrics

    func lyrics(for request: CatalogLyricsRequest) async throws -> SourceLyrics {
        let rid = request.playbackID
        for httpsStatus in ["1", "0"] {
            guard let url = PlatformHTTP.url(
                "https://m.kuwo.cn/newh5/singles/songinfoandlrc",
                query: [("musicId", rid), ("httpsStatus", httpsStatus)]
            ) else { continue }
            var urlRequest = URLRequest(url: url)
            urlRequest.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            guard let json = try? await PlatformHTTP.jsonObject(session, urlRequest),
                  let rows = PlatformJSON.dictionary(json["data"])?["lrclist"] as? [Any],
                  !rows.isEmpty else { continue }
            var lines: [String] = []
            for row in rows {
                guard let dict = row as? [String: Any],
                      let time = PlatformJSON.double(dict["time"]),
                      let text = PlatformJSON.string(dict["lineLyric"]) else { continue }
                let minutes = Int(time) / 60
                let seconds = time - Double(minutes * 60)
                lines.append(String(format: "[%02d:%05.2f]%@", minutes, seconds, text))
            }
            if !lines.isEmpty {
                return SourceLyrics(
                    original: lines.joined(separator: "\n"),
                    translated: nil, provenance: .official
                )
            }
        }
        throw MusicServiceError.lyricsUnavailable
    }

    // MARK: Web API (Secret-signed)

    private func webAPI(
        path: String,
        query: [(String, String)],
        referer: String
    ) async throws -> [String: Any] {
        await ensureHM()
        var items = query
        items.append(("httpsStatus", "1"))
        items.append(("reqId", Self.randomReqID()))
        guard let url = PlatformHTTP.url("https://www.kuwo.cn" + path, query: items) else {
            throw MusicServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(webCookie, forHTTPHeaderField: "Cookie")
        request.setValue(
            Self.buildSecret(token: hmValue ?? Self.fallbackHMValue,
                             key: hmKey ?? Self.fallbackHMKey),
            forHTTPHeaderField: "Secret"
        )
        return try await PlatformHTTP.jsonObject(session, request)
    }

    private var webCookie: String {
        var parts = ["\(hmKey ?? Self.fallbackHMKey)=\(hmValue ?? Self.fallbackHMValue)"]
        if let userid { parts.append("userid=\(userid)") }
        if let sid { parts.append("sid=\(sid)") }
        if let websid = credential?["websid"] { parts.append("websid=\(websid)") }
        if let kwToken = credential?["kw_token"] { parts.append("kw_token=\(kwToken)") }
        return parts.joined(separator: "; ")
    }

    private func ensureHM() async {
        if hmKey != nil { return }
        if let storedKey = credential?["hm_key"], let storedValue = credential?["hm_val"] {
            hmKey = storedKey
            hmValue = storedValue
            return
        }
        // Anonymous Hm_Iuvt cookie from the homepage.
        if let url = URL(string: "https://www.kuwo.cn/") {
            var request = URLRequest(url: url)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            if let (_, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse,
               let setCookie = http.value(forHTTPHeaderField: "Set-Cookie") {
                for part in setCookie.split(separator: ";") {
                    let pair = part.trimmingCharacters(in: .whitespaces)
                    if pair.hasPrefix("Hm_Iuvt_"),
                       let equal = pair.firstIndex(of: "=") {
                        hmKey = String(pair[..<equal])
                        hmValue = String(pair[pair.index(after: equal)...])
                        return
                    }
                }
            }
        }
        hmKey = Self.fallbackHMKey
        hmValue = Self.fallbackHMValue
    }

    private static func randomReqID() -> String {
        func hex(_ count: Int) -> String {
            (0..<count).map { _ in String("0123456789abcdef".randomElement()!) }.joined()
        }
        return "\(hex(8))-\(hex(4))-4\(hex(3))-8\(hex(3))-\(hex(12))"
    }

    /// Secret derivation copied from the web client's algorithm.
    static func buildSecret(token: String, key: String) -> String {
        let digits = key.utf8.map { String($0) }.joined()
        let span = digits.count / 5
        let digitChars = Array(digits)
        func digit(at index: Int) -> Character {
            index < digitChars.count ? digitChars[index] : "2"
        }
        var oString = String([digit(at: span), digit(at: 2 * span),
                              digit(at: 3 * span), digit(at: 4 * span)])
        if 5 * span < digits.count {
            oString.append(digit(at: 5 * span))
        }
        let o = Int64(oString) ?? 2
        let l = Int64((key.count + 1) / 2)
        let c: Int64 = 2147483647
        let d = Int.random(in: 0..<100_000_000)
        var n = digits + String(d)
        while n.count > 10 {
            if n.count - 10 > 19 {
                let chars = Array(n)
                let a = Int64(String(chars[10])) ?? 0
                var b = Int64(String(chars[19..<28])) ?? 0
                b = (b % 10 >= 5) ? b / 10 + 1 : b / 10
                n = String(a + b)
            } else {
                let head = Int64(n.prefix(10)) ?? 0
                let tail = Int64(n.dropFirst(10)) ?? 0
                n = String(head + tail)
            }
        }
        var value = (o * (Int64(n) ?? 0) + l) % c
        var out = ""
        for byte in token.utf8 {
            let offset = UInt8(Double(value) / 2147483647.0 * 255)
            out += String(format: "%02x", byte ^ offset)
            value = (o * value + l) % c
        }
        out += String(format: "%08x", d)
        return out
    }

    // MARK: Mapping

    private func mapTracks(_ rows: [[String: Any]]) -> [MusicTrackSnapshot] {
        var seen = Set<String>()
        return rows.compactMap(mapTrack).filter { seen.insert($0.id).inserted }
    }

    private func mapTrack(_ row: [String: Any]) -> MusicTrackSnapshot? {
        var rid = PlatformJSON.firstString(row, [
            "MUSICRID", "rid", "musicrid", "DC_TARGETID", "id", "ID", "musicId",
        ]) ?? ""
        if rid.hasPrefix("MUSIC_") { rid = String(rid.dropFirst("MUSIC_".count)) }
        guard !rid.isEmpty, rid.allSatisfy(\.isNumber) else { return nil }
        guard let title = PlatformJSON.firstString(row, [
            "SONGNAME", "name", "songName", "NAME", "songname",
        ]) else { return nil }
        let artist = PlatformJSON.firstString(row, ["ARTIST", "artist"])
            .map { $0.replacingOccurrences(of: "&", with: " / ") }
        let album = PlatformJSON.firstString(row, ["ALBUM", "album"]) ?? ""
        var cover = PlatformJSON.firstString(row, [
            "web_albumpic_short", "albumpic", "PICPATH", "hts_MVPIC", "pic",
        ])
        if let value = cover {
            if value.hasPrefix("http://") {
                cover = "https://" + value.dropFirst("http://".count)
            } else if !value.hasPrefix("https://") {
                var path = value.replacingOccurrences(of: "{size}", with: "500")
                let segments = path.split(separator: "/", maxSplits: 1)
                if segments.count == 2, segments[0].allSatisfy(\.isNumber) {
                    path = "500/" + segments[1]
                }
                cover = "https://img1.kuwo.cn/star/albumcover/" + path
            }
        }
        let duration = PlatformJSON.double(
            row["DURATION"] ?? row["duration"] ?? row["durationtime"]
        ) ?? 0
        return MusicTrackSnapshot(
            source: .kuwo,
            catalogID: rid,
            playbackID: rid,
            title: title,
            artists: artist.map { [$0] } ?? [],
            album: album,
            pictureID: cover,
            lyricID: rid,
            duration: duration
        )
    }
}
