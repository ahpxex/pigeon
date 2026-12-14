import Foundation
import PigeonLink
import PigeonTranscript

/// Driver routes for the iPhone link (Settings → iPhone), so pairing and
/// the phone protocol can be tested end to end with a stand-in phone
/// (`link-check` in Packages/PigeonKit) over a real connection.
///
///   GET  /mobile/state     -> {enabled, port, error, macName, ghostty,
///                              devices: [{id, name, connected}],
///                              pairing: {url, paired, fingerprint}?,
///                              relay: {url|null, state|null, reason|null, room|null,
///                                      sent, received, refuseLAN}}
///   POST /mobile/relay     <- {url: "ws://127.0.0.1:…"|"wss://…"|null}
///                              use this relay (null: none) instead of the
///                              setting, in memory only; {reset: true} goes
///                              back to the setting. Set it before enabling
///                              the link so tests never reach the real relay.
///                              {refuseLAN: bool} refuses phones on the LAN
///                              (they come through the relay instead).
///   POST /mobile/enable    <- {enabled}  (same as the Settings toggle)
///   POST /mobile/pair      -> {url}      show a new pairing code
///   POST /mobile/pair/end                close the code
///   POST /mobile/unpair    <- {id}
///   GET  /mobile/transcripts -> {root, roots: {<agent>: path}, sessions: {<surface>: path|null}}
///                              the transcript each agent session reads from;
///                              root is Claude Code's
///   POST /mobile/transcripts <- {agent?: "claude-code"|"codex"|"pi", root: path|null}
///                              where that agent's transcripts may be read
///                              from (null: the real ~/.claude/projects,
///                              ~/.codex/sessions, ~/.pi/agent/sessions);
///                              in memory only
extension DriverServer {
    @MainActor
    func handleMobileRoute(_ request: LocalHTTP.Request) -> LocalHTTP.Response? {
        let service = MobileService.shared
        switch (request.method, request.path) {
        case ("GET", "/mobile/state"):
            return LocalHTTP.Response(json: Self.mobileState(service))

        case ("POST", "/mobile/enable"):
            guard let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let enabled = json["enabled"] as? Bool
            else { return LocalHTTP.Response(status: 400, error: "expected {enabled}") }
            service.setEnabled(enabled)
            return LocalHTTP.Response(json: Self.mobileState(service))

        case ("POST", "/mobile/pair"):
            service.beginPairing()
            guard let pairing = service.pairing else {
                return LocalHTTP.Response(status: 409, error: "not listening (enable first, wait for a port)")
            }
            return LocalHTTP.Response(json: ["url": pairing.code.url.absoluteString])

        case ("POST", "/mobile/pair/end"):
            service.endPairing()
            return LocalHTTP.Response(json: ["ok": true])

        case ("POST", "/mobile/unpair"):
            guard let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let id = json["id"] as? String
            else { return LocalHTTP.Response(status: 400, error: "expected {id}") }
            service.unpair(id)
            return LocalHTTP.Response(json: Self.mobileState(service))

        case ("POST", "/mobile/relay"):
            guard let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] else {
                return LocalHTTP.Response(status: 400, error: "expected {url} or {reset: true}")
            }
            if let refuse = json["refuseLAN"] as? Bool {
                MobileService.refuseLAN = refuse
                return LocalHTTP.Response(json: Self.mobileState(service))
            }
            if json["reset"] as? Bool == true {
                MobileService.relayOverride = nil
            } else if json.keys.contains("url") {
                if let text = json["url"] as? String {
                    guard let url = URL(string: text), Relay.accepts(url) else {
                        return LocalHTTP.Response(status: 400, error: "not a relay address Pigeon uses")
                    }
                    MobileService.relayOverride = .some(url)
                } else {
                    MobileService.relayOverride = .some(nil)
                }
            } else {
                return LocalHTTP.Response(status: 400, error: "expected {url} or {reset: true}")
            }
            service.updateRelay()
            return LocalHTTP.Response(json: Self.mobileState(service))

        case ("GET", "/mobile/transcripts"):
            return LocalHTTP.Response(json: Self.transcriptState())

        case ("POST", "/mobile/transcripts"):
            guard let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  json.keys.contains("root"),
                  let format = TranscriptFormat(rawValue: json["agent"] as? String ?? "claude-code")
            else { return LocalHTTP.Response(status: 400, error: "expected {agent?: claude-code|codex|pi, root: path|null}") }
            AgentSessions.transcriptRoots[format] = (json["root"] as? String).map { URL(fileURLWithPath: $0) }
                ?? format.defaultRoot()
            return LocalHTTP.Response(json: Self.transcriptState())

        default:
            return nil
        }
    }

    @MainActor
    private static func transcriptState() -> [String: Any] {
        [
            "root": AgentSessions.transcriptRoots[.claudeCode]?.path as Any? ?? NSNull(),
            "roots": Dictionary(uniqueKeysWithValues: AgentSessions.transcriptRoots.map { ($0.key.rawValue, $0.value.path) }),
            "sessions": AgentSessions.shared.sessions.mapValues { $0.transcript?.url.path as Any? ?? NSNull() },
        ]
    }

    @MainActor
    private static func mobileState(_ service: MobileService) -> [String: Any] {
        var state: [String: Any] = [
            "enabled": service.isEnabled,
            "port": service.port.map { Int($0) as Any } ?? NSNull(),
            "error": service.lastError ?? NSNull(),
            "macName": service.macName,
            "ghostty": Ghostty.version,
            "devices": service.devices.map { device in
                ["id": device.id, "name": device.name, "connected": service.connected.contains(device.id)]
            },
        ]
        var relay: [String: Any] = [
            "url": service.relayURL?.absoluteString ?? NSNull(),
            "room": service.macKey.map { Relay.room(for: $0.publicKey.rawRepresentation) } ?? NSNull(),
            "state": NSNull(), "reason": NSNull(),
            "sent": service.relaySeat?.traffic.sent ?? 0, "received": service.relaySeat?.traffic.received ?? 0,
            "refuseLAN": MobileService.refuseLAN,
        ]
        switch service.relayState {
        case .connecting: relay["state"] = "connecting"
        case .seated: relay["state"] = "seated"
        case .waiting(let reason, _): relay["state"] = "waiting"; relay["reason"] = reason
        case .stopped: relay["state"] = "stopped"
        case nil: break
        }
        state["relay"] = relay
        if let pairing = service.pairing {
            state["pairing"] = ["url": pairing.code.url.absoluteString,
                                "fingerprint": pairing.code.fingerprint,
                                "paired": pairing.paired?.name ?? NSNull()]
        }
        return state
    }
}
