import Foundation
import MultumCore

extension TeamsProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        try await readWithRenewal(account: account, credentials: credentials) { current in
            try await TeamsChatServiceClient.conversationInformation(account: account, conversation: conversation, credentials: current)
        }
    }

    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation {
        try await readWithRenewal(account: account, credentials: credentials) { current in
            try await TeamsChatServiceClient.contactInformation(account: account, contact: contact, credentials: current)
        }
    }

    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? {
        guard let current = try? await resolvedProfileCredentials(account: account, credentials: credentials) else { return contact.avatarURL }
        return await TeamsChatServiceClient.fetchAndCacheAvatar(
            accountID: account.id, conversationID: "contact:\(contact.id)",
            selfMRI: TeamsChatServiceClient.selfMRI(from: current), title: contact.name,
            pictureURL: contact.avatarURL, peerMRI: contact.id, isGroup: false,
            skypeToken: TeamsChatServiceClient.skypeToken(from: current) ?? "",
            mtToken: TeamsChatServiceClient.mtToken(from: current), graphToken: TeamsChatServiceClient.graphToken(from: current),
            mtBaseURL: TeamsChatServiceClient.mtBaseURL(from: current), region: nil,
            cookieHeader: TeamsChatServiceClient.cookieHeader(from: current)
        ) ?? contact.avatarURL
    }

    private func resolvedProfileCredentials(account: Account, credentials: AccountCredentials) async throws -> AccountCredentials {
        try await readWithRenewal(account: account, credentials: credentials) { $0 }
    }
}

extension TeamsChatServiceClient {
    static func profileFields(_ object: [String: Any]) -> [InformationField] {
        let keys: [(String, String)] = [
            ("givenName", "First name"), ("surname", "Last name"), ("email", "Email"), ("mail", "Email"),
            ("userPrincipalName", "Account"), ("jobTitle", "Job title"), ("department", "Department"),
            ("companyName", "Company"), ("tenantName", "Organization"), ("officeLocation", "Office"),
            ("office", "Office"), ("businessPhones", "Work phone"), ("mobilePhone", "Mobile phone"),
            ("telephoneNumber", "Phone"), ("city", "City"), ("state", "State"), ("country", "Country"),
            ("streetAddress", "Address"), ("postalCode", "Postal code"), ("preferredLanguage", "Language"),
            ("alias", "Username"), ("sipProxyAddress", "Teams address"),
            ("userType", "Account type")
        ]
        var fields: [InformationField] = []
        for (key, label) in keys {
            let values = (object[key] as? [String]) ?? (object[key] as? String).map { [$0] } ?? []
            for value in values {
                let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let field = InformationField(label, cleaned)
                if !cleaned.isEmpty && !fields.contains(field) { fields.append(field) }
            }
        }
        for phone in object["phones"] as? [[String: Any]] ?? [] {
            if let value = (phone["number"] ?? phone["phoneNumber"] ?? phone["value"]) as? String, !value.isEmpty {
                let type = (phone["type"] ?? phone["phoneType"]) as? String ?? "Phone"
                let field = InformationField(type.capitalized, value)
                if !fields.contains(field) { fields.append(field) }
            }
        }
        for address in object["smtpAddresses"] as? [String] ?? [] {
            let value = address.replacingOccurrences(of: "(?i)^smtp:", with: "", options: .regularExpression)
            let field = InformationField("Email", value)
            if value.contains("@"), !fields.contains(field) { fields.append(field) }
        }
        if let enabled = object["accountEnabled"] as? Bool {
            fields.append(InformationField("Account status", enabled ? "Active" : "Disabled"))
        }
        return fields
    }

    static func contactProfiles(_ objects: [[String: Any]], selfMRI: String?) -> [String: ContactInformation] {
        var result: [String: ContactInformation] = [:]
        for object in objects {
            let rawID = (object["mri"] ?? object["userId"] ?? object["objectId"] ?? object["id"]) as? String ?? ""
            guard !rawID.isEmpty else { continue }
            let id = rawID.contains(":") ? rawID : "8:orgid:\(rawID)"
            let name = (object["displayName"] ?? object["displayname"]) as? String ?? id
            let avatar = normalizePictureURL((object["profileImageUrl"] ?? object["picture"]) as? String)
            result[id] = ContactInformation(id: id, name: name, avatarURL: avatar, fields: profileFields(object),
                                            isSelf: id.caseInsensitiveCompare(selfMRI ?? "") == .orderedSame)
        }
        return result
    }

    private static func directoryProfiles(_ ids: [String], credentials: AccountCredentials) async throws -> [String: ContactInformation] {
        let people = Array(Set(ids.filter { $0.hasPrefix("8:orgid:") })).sorted()
        guard !people.isEmpty else { return [:] }
        let base = mtBaseURL(from: credentials) ?? "https://teams.cloud.microsoft/api/mt"
        let url = URL(string: base + "/beta/users/fetch?isMailAddress=false&enableGuest=true&skypeTeamsInfo=true&canBeSmtpAddress=false")!
        var variants: [[String: String]] = []
        if let token = mtToken(from: credentials) { variants.append(["Authorization": "Bearer \(token)"]) }
        if let cookies = cookieHeader(from: credentials) { variants.append(["Cookie": cookies, "Referer": "https://teams.cloud.microsoft/"]) }
        var result: [String: ContactInformation] = [:]
        var hadFailure = false
        for start in stride(from: 0, to: people.count, by: 50) {
            let batch = Array(people[start..<min(start + 50, people.count)])
            var resolved: [String: ContactInformation]?
            for headers in variants {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = 20
                for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(batch)
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = (object["value"] ?? object["resolvedUsers"]) as? [[String: Any]] else { continue }
                resolved = contactProfiles(rows, selfMRI: selfMRI(from: credentials))
                break
            }
            if let resolved {
                result.merge(resolved, uniquingKeysWith: { _, new in new })
            } else {
                hadFailure = true
            }
        }
        if result.isEmpty && hadFailure {
            throw ProviderError.networkFailure("Teams contact profiles are unavailable.")
        }
        return result
    }

    private static func graphProfile(_ id: String, credentials: AccountCredentials) async throws -> [String: Any] {
        guard let token = graphToken(from: credentials) else { throw ProviderError.missingCredentials("Teams directory access is unavailable.") }
        let uuid = id.replacingOccurrences(of: "8:orgid:", with: "")
        let select = "id,displayName,givenName,surname,mail,userPrincipalName,jobTitle,department,companyName,officeLocation,businessPhones,mobilePhone,city,state,country,postalCode,streetAddress,preferredLanguage,userType"
        var request = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/users/\(encodePathSegment(uuid))?$select=\(select)")!)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProviderError.networkFailure("Teams directory details are unavailable for this contact.")
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    static func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation {
        var enriched = contact
        let profiles = try? await directoryProfiles([contact.id], credentials: credentials)
        if let profile = profiles?[contact.id] {
            enriched.name = profile.name
            enriched.avatarURL = profile.avatarURL ?? enriched.avatarURL
            enriched.fields = Array(Set(enriched.fields + profile.fields)).sorted { $0.label < $1.label }
        }
        if let graph = try? await graphProfile(contact.id, credentials: credentials) {
            enriched.fields = Array(Set(enriched.fields + profileFields(graph))).sorted { $0.label < $1.label }
            if let name = graph["displayName"] as? String, !name.isEmpty { enriched.name = name }
        }
        return enriched
    }

    private static func fetchThreadWithMembers(base: String, threadID: String, token: String) async throws -> ([String: Any], [[String: Any]]) {
        let endpoint = URL(string: base + "/threads/" + encodePathSegment(threadID) + "?view=msnp24Equivalent")!
        let data = try await performRequest(url: endpoint, method: "GET", token: token)
        let object = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let properties = object["properties"] as? [String: Any] ?? [:]
        var members = object["members"] as? [[String: Any]] ?? []
        var next = (object["members@odata.nextLink"] ?? object["nextLink"]) as? String
        var visited: Set<String> = []
        while let link = next, !link.isEmpty {
            guard visited.insert(link).inserted, visited.count <= 50,
                  let url = URL(string: link, relativeTo: endpoint)?.absoluteURL,
                  url.scheme == "https", url.host == endpoint.host else {
                throw ProviderError.protocolError("Teams returned an invalid participant list continuation.")
            }
            let page = try await performRequest(url: url, method: "GET", token: token)
            let values = (try JSONSerialization.jsonObject(with: page) as? [String: Any]) ?? [:]
            members += values["members"] as? [[String: Any]] ?? []
            next = (values["members@odata.nextLink"] ?? values["nextLink"]) as? String
        }
        return (properties, members)
    }

    private static func fetchGraphGroupMembers(groupID: String, credentials: AccountCredentials) async -> [[String: Any]] {
        guard let token = graphToken(from: credentials),
              let initialURL = URL(string: "https://graph.microsoft.com/v1.0/groups/\(encodePathSegment(groupID))/members?$select=id,displayName,mail,userPrincipalName,jobTitle&$top=100") else {
            return []
        }
        var members: [[String: Any]] = []
        var nextURL: URL? = initialURL
        var visited: Set<String> = []
        while let url = nextURL, visited.insert(url.absoluteString).inserted, visited.count <= 50 {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["value"] as? [[String: Any]] else {
                break
            }
            for row in rows {
                guard let id = row["id"] as? String, !id.isEmpty else { continue }
                let mri = id.contains(":") ? id : "8:orgid:\(id)"
                var member: [String: Any] = ["id": mri]
                if let name = row["displayName"] as? String, !name.isEmpty {
                    member["displayName"] = name
                }
                members.append(member)
            }
            if let nextLink = object["@odata.nextLink"] as? String,
               let parsed = URL(string: nextLink),
               parsed.scheme == "https",
               parsed.host == "graph.microsoft.com" {
                nextURL = parsed
            } else {
                nextURL = nil
            }
        }
        return members
    }

    static func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        guard let token = skypeToken(from: credentials) else { throw ProviderError.missingCredentials("Sign in to Teams to load chat details.") }
        let base = baseURL(from: credentials)
        let remoteID = normalizeConversationID(conversation.remoteID)
        var (properties, members) = try await fetchThreadWithMembers(base: base, threadID: remoteID, token: token)
        if conversation.isGroup, members.count <= 1, remoteID.contains("@thread.tacv2") {
            // Standard Teams channels often list only the current user on the channel thread;
            // the full roster lives on the parent team thread or its backing Microsoft 365 group.
            if let parentThreadID = properties["parentThreadId"] as? String,
               !parentThreadID.isEmpty,
               parentThreadID != remoteID,
               let (_, parentMembers) = try? await fetchThreadWithMembers(base: base, threadID: parentThreadID, token: token),
               parentMembers.count > members.count {
                members = parentMembers
            }
            if members.count <= 1,
               let groupID = properties["groupId"] as? String,
               !groupID.isEmpty {
                let groupMembers = await fetchGraphGroupMembers(groupID: groupID, credentials: credentials)
                if groupMembers.count > members.count {
                    members = groupMembers
                }
            }
        }
        var ids = members.compactMap { ($0["id"] ?? $0["mri"]) as? String }
        if let creator = properties["creator"] as? String, !creator.isEmpty {
            ids.append(creator)
        }
        let profiles = try? await directoryProfiles(ids, credentials: credentials)
        let profilesByLowerID = profiles.map { Dictionary($0.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first }) }
        var contacts: [ContactInformation] = []
        var seen: Set<String> = []
        for member in members {
            guard let id = (member["id"] ?? member["mri"]) as? String, seen.insert(id.lowercased()).inserted else { continue }
            var contact = profilesByLowerID?[id.lowercased()] ?? ContactInformation(id: id, name: member["displayName"] as? String ?? id,
                isSelf: id.caseInsensitiveCompare(selfMRI(from: credentials) ?? "") == .orderedSame)
            if let role = member["role"] as? String, !role.isEmpty { contact.fields.append(InformationField("Role", role)) }
            contacts.append(contact)
        }
        contacts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if !conversation.isGroup {
            let peerID = inferPeerMRI(conversationID: remoteID, lastMessage: nil, members: members,
                                      selfMRI: selfMRI(from: credentials), isGroup: false)
            if let peerID {
                var peer = contacts.first(where: { $0.id == peerID }) ?? ContactInformation(id: peerID, name: conversation.title)
                peer.avatarURL = peer.avatarURL ?? conversation.avatarURL
                peer = try await contactInformation(account: account, contact: peer, credentials: credentials)
                return ConversationInformation(title: peer.name, avatarURL: peer.avatarURL, fields: peer.fields, participants: [peer])
            }
        }
        var fields = [InformationField("Participants", String(contacts.count))]
        if let description = properties["description"] as? String, !description.isEmpty { fields.append(InformationField("Description", description)) }
        if let creator = properties["creator"] as? String {
            fields.append(InformationField("Created by", profilesByLowerID?[creator.lowercased()]?.name ?? creator))
        }
        if let raw = properties["createdat"], let millis = Double(String(describing: raw)) {
            fields.append(InformationField("Created", Date(timeIntervalSince1970: millis / 1000).formatted(date: .abbreviated, time: .shortened)))
        }
        var avatar = normalizePictureURL((properties["picture"] ?? properties["pictureUrl"]) as? String) ?? conversation.avatarURL
        if let remoteAvatar = avatar, remoteAvatar.hasPrefix("https://") {
            avatar = await fetchAndCacheAvatar(accountID: account.id, conversationID: remoteID,
                selfMRI: selfMRI(from: credentials), title: conversation.title, pictureURL: remoteAvatar,
                peerMRI: nil, isGroup: true, skypeToken: token, mtToken: mtToken(from: credentials),
                graphToken: graphToken(from: credentials), mtBaseURL: mtBaseURL(from: credentials),
                region: nil, cookieHeader: cookieHeader(from: credentials)) ?? avatar
        }
        return ConversationInformation(title: properties["topic"] as? String ?? conversation.title, avatarURL: avatar,
                                       fields: fields, participants: contacts,
                                       warning: profiles == nil && !ids.isEmpty ? "Some contact details could not be loaded." : nil)
    }
}
