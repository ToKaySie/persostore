//
//  EMProxyWrapper.swift
//  SideStore
//
//  Created by Magesh K on 22/02/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import Minimuxer

// PersoStore : EMProxy ne doit etre demarre qu'UNE seule fois par processus.
// Un second start() (ex. refresh en arriere-plan alors qu'EMProxy tourne deja) provoquait une
// boucle infinie de logs ("Unable to set UDP timeout / Rebinding to socket") et 2,1 Go de logs.
private let emProxyStateLock = NSLock()
private var emProxyIsRunning = false

func startEMProxy(bindAddress: String = AppConstants.Proxy.serverURL) async throws {
    debugLog("[SideStore] startEMProxy(\(bindAddress)) invoked")
    defer { debugLog("[SideStore] startEMProxy() completed") }

    #if targetEnvironment(simulator)
    debugLog("[SideStore] startEMProxy() is no-op on simulator")
    #else
    emProxyStateLock.lock()
    if emProxyIsRunning {
        emProxyStateLock.unlock()
        debugLog("[SideStore] startEMProxy() skipped: already running")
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
