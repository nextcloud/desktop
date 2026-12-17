// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

/// Successful DAV property groups from a single-item read.
struct DAVProperties {
    let groups: [XMLElement]

    init?(_ body: Data) {
        let dav = "DAV:"
        guard !body.isEmpty,
              let document = try? XMLDocument(data: body, options: [.nodeLoadExternalEntitiesNever, .nodePreserveCDATA]),
              let responses = document.rootElement()?.elements(forLocalName: "response", uri: dav),
              responses.count == 1,
              let response = responses.first
        else { return nil }

        groups = response.elements(forLocalName: "propstat", uri: dav).compactMap { group in
            let statuses = group.elements(forLocalName: "status", uri: dav)
            let properties = group.elements(forLocalName: "prop", uri: dav)
            guard statuses.count == 1,
                  let status = statuses.first?.stringValue,
                  status.wholeMatch(of: #/HTTP/[0-9]+(?:\.[0-9]+)? 200(?: .*)?/#) != nil,
                  properties.count == 1
            else { return nil }
            return properties.first
        }
    }

    /// Lock verification needs one explicit value, even when NKFile supplies a default.
    func value(_ name: String, namespace: String = "http://nextcloud.org/ns") -> String? {
        let matches = groups.flatMap { $0.elements(forLocalName: name, uri: namespace) }
        guard matches.count == 1,
              let property = matches.first,
              property.childCount == 1,
              property.children?.first?.kind == .text
        else { return nil }
        return property.stringValue
    }
}
