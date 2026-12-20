//
//  EMProxyWrapper.swift
//  SideStore
//
//  Created by Magesh K on 22/02/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import Minimuxer
import Network

// PersoStore : EMProxy ne doit etre demarre qu'UNE seule fois par processus.
// Un second start() (ex. refresh en arriere-plan alors qu'EMProxy tourne deja) provoquait une
// boucle infinie de logs ("Unable to set UDP timeout / Rebinding to socket") et 2,1 Go de logs.
private let emProxyStateLock = NSLock()
private var emProxyIsRunning = false

// PersoStore : quand l'app est reveillee en arriere-plan (intent "Refresh All Apps") apres une
// longue suspension, la session WireGuard d'EMProxy peut avoir expire : les probes TCP vers
// 10.7.0.1 echouent alors que le tunnel WireGuard est actif, et le refresh echoue avec
// "ProfileInstall:". Une connexion NWConnection vers le port lockdownd du pair force le
// handshake WireGuard -> EMProxy a se re-etablir (meme mecanisme que probeVPNHandshake au boot).
private func probeTunnelHost(_ host: String, port: UInt16, timeout: TimeInterval = 1.0) async -> Bool {
    guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
    let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
    let states = AsyncStream<NWConnection.State> { continuation in
        connection.stateUpdateHandler = { state in
            continuation.yield(state)
        }
        continuation.onTermination = { @Sendable _ in
            connection.cancel()
        }
        connection.start(queue: .global())
    }
    return await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await state in states {
                switch state {
                case .ready:
                    connection.cancel()
                    return true
                case .failed, .cancelled:
                    return false
                default:
                    continue
                }
            }
            return false
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            connection.cancel()
            return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        return result
    }
}

private func primeVPNHandshake() async {
    let config = ConnectionConfig.shared
    let overrideIp = config.overrideTunnelPeerIp.trimmingCharacters(in: .whitespacesAndNewlines)
    var hosts: [String] = []
    if !overrideIp.isEmpty {
        hosts.append(overrideIp)
    }
    if let peer = config.tunnelPeerIp, !peer.isEmpty, !hosts.contains(peer) {
        hosts.append(peer)
    }
    for fallback in ["10.7.0.1", "10.7.0.0"] where !hosts.contains(fallback) {
        hosts.append(fallback)
    }
    let port = AppConstants.Minimuxer.lockdowndPort
    let deadline = Date().addingTimeInterval(6.0)
    while Date() < deadline {
        for host in hosts {
            if await probeTunnelHost(host, port: port) {
                debugLog("[SideStore] primeVPNHandshake succeeded via \(host):\(port)")
                return
            }
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
    }
    debugLog("[SideStore] primeVPNHandshake timed out")
}

func startEMProxy(bindAddress: String = AppConstants.Proxy.serverURL) async throws {
    debugLog("[SideStore] startEMProxy(\(bindAddress)) invoked")
    defer { debugLog("[SideStore] startEMProxy() completed") }

    #if targetEnvironment(simulator)
    debugLog("[SideStore] startEMProxy() is no-op on simulator")
    #else
    emProxyStateLock.lock()
    if emProxyIsRunning {
        emProxyStateLock.unlock()
        debugLog("[SideStore] startEMProxy() already running -> re-priming VPN handshake")
        await bindConnectionConfig()
        await primeVPNHandshake()
        await minimuxer.network.refreshEndpoint()
        return
    }
    emProxyIsRunning = true
    emProxyStateLock.unlock()

    let components = bindAddress.split(separator: ":")
    guard components.count >= 1 && components.count <= 2 else {
        debugLog("[SideStore] startEMProxy() invalid bindAddress format: \(bindAddress)")
        throw EMProxyError.invalidSocketAddress(bindAddress)
    }

    await bindConnectionConfig()

    let host = ConnectionConfig.shared.wireguardServerHost
    let port = ConnectionConfig.shared.wireguardServerPort
    let overrideIp = ConnectionConfig.shared.overrideTunnelPeerIp.trimmingCharacters(in: .whitespacesAndNewlines)
    let initialHandshakePeer = !overrideIp.isEmpty ? overrideIp : (ConnectionConfig.shared.tunnelPeerIp ?? "")
    let lockdowndPort = AppConstants.Minimuxer.lockdowndPort
    
    minimuxer.emproxy.setHandshakeClient(host: initialHandshakePeer, port: lockdowndPort, enabled: !initialHandshakePeer.isEmpty)
    
    do {
        try await minimuxer.emproxy.start(host: host, port: port)
    } catch {
        emProxyStateLock.lock()
        emProxyIsRunning = false
        emProxyStateLock.unlock()
        debugLog("[SideStore] startEMProxy() failed with error: \(error)")
        throw error
    }
    #endif
}

func stopEMProxy() async throws {
    debugLog("[SideStore] stopEMProxy() invoked")
    defer { debugLog("[SideStore] stopEMProxy() completed") }

    #if targetEnvironment(simulator)
    debugLog("[SideStore] stopEMProxy() is no-op on simulator")
    #else
    do {
        try await minimuxer.emproxy.stop()
        emProxyStateLock.lock()
        emProxyIsRunning = false
        emProxyStateLock.unlock()
    } catch {
        debugLog("[SideStore] stopEMProxy() failed with error: \(error)")
        throw error
    }
    #endif
}
