//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Network
import WebKit

/// Where a spread's web view sends every connection to a host outside the publication: its data
/// store's only proxy, with no failover to a direct connection.
struct EPUBNetworkDeadEnd {
    /// An IPv4 multicast address. TCP connects to one host only, so a connection there fails at
    /// once, and no process can listen there to read the outside host names the proxy is asked
    /// for. The navigator holds no socket for it, so there is nothing to open or keep open.
    static let unreachable = EPUBNetworkDeadEnd(endpoint: .hostPort(host: "224.0.0.1", port: 9))

    /// Where the proxy connects.
    let endpoint: NWEndpoint

    /// A store of its own that keeps nothing, whose only proxy is this dead end.
    func dataStore() -> WKWebsiteDataStore {
        let store = WKWebsiteDataStore.nonPersistent()
        var proxy = ProxyConfiguration(httpCONNECTProxy: endpoint)
        proxy.allowFailover = false
        store.proxyConfigurations = [proxy]
        return store
    }
}
