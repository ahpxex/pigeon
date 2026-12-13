import Foundation

/// Driver routes for terminal mirroring (what a phone sees), so the
/// fidelity of "snapshot, then every event after it" can be checked
/// without a phone, a network or encryption in the way.
///
///   POST /mirror/subscribe   <- {id?}   (tab id; default selected)
///                            -> {subscription}
///   GET  /mirror/frames?subscription=…
///                            -> {frames: [{kind: snapshot|output, data: base64}
///                                        | {kind: resize, cols, rows,
///                                           cellWidth, cellHeight}
///                                        | {kind: closed}]}
///                               everything queued since the last call
///   POST /mirror/resync      <- {subscription}   ask for a fresh snapshot
///   POST /mirror/unsubscribe <- {subscription}
extension DriverServer {
    @MainActor
    private static var mirrorSubscriptions: [String: TerminalBroadcast.Subscription] = [:]

    @MainActor
    func handleMirrorRoute(_ request: LocalHTTP.Request, manager: TabManager?) -> LocalHTTP.Response? {
        switch (request.method, request.path) {
        case ("POST", "/mirror/subscribe"):
            let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]
            let tab: TerminalTab?
            if let id = json["id"] as? String {
                tab = TabManager.all.flatMap(\.tabs).first { $0.id.uuidString == id }
            } else {
                tab = manager?.selectedTab
            }
            guard let tab else { return LocalHTTP.Response(status: 404, error: "no such tab") }
            guard let subscription = tab.broadcast.subscribe(wake: {}) else {
                return LocalHTTP.Response(status: 409, error: "tab is closing")
            }
            let token = UUID().uuidString
            Self.mirrorSubscriptions[token] = subscription
            return LocalHTTP.Response(json: ["subscription": token])

        case ("GET", "/mirror/frames"):
            guard let token = request.query["subscription"],
                  let subscription = Self.mirrorSubscriptions[token]
            else { return LocalHTTP.Response(status: 404, error: "no such subscription") }
            let frames = subscription.drain().map { frame -> [String: Any] in
                switch frame {
                case .snapshot(let data):
                    return ["kind": "snapshot", "data": data.base64EncodedString()]
                case .output(let data):
                    return ["kind": "output", "data": data.base64EncodedString()]
                case .resize(let size):
                    return ["kind": "resize", "cols": size.cols, "rows": size.rows,
                            "cellWidth": size.cellWidth, "cellHeight": size.cellHeight]
                case .closed:
                    return ["kind": "closed"]
                }
            }
            return LocalHTTP.Response(json: ["frames": frames])

        case ("POST", "/mirror/resync"), ("POST", "/mirror/unsubscribe"):
            guard let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let token = json["subscription"] as? String,
                  let subscription = Self.mirrorSubscriptions[token]
            else { return LocalHTTP.Response(status: 404, error: "no such subscription") }
            if request.path == "/mirror/resync" {
                subscription.resync()
            } else {
                subscription.cancel()
                Self.mirrorSubscriptions[token] = nil
            }
            return LocalHTTP.Response(json: ["ok": true])

        default:
            return nil
        }
    }
}
