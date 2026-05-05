import Foundation

#if DEBUG
@MainActor
enum DebugAutoSSHBootstrap {
    static func seedSavedServerFromEnvironment() -> String? {
        let env = ProcessInfo.processInfo.environment
        guard env["CODEXIOS_SIM_AUTO_SSH"] == "1",
              let host = env["CODEXIOS_SIM_AUTO_SSH_HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty,
              let user = env["CODEXIOS_SIM_AUTO_SSH_USER"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !user.isEmpty else {
            return nil
        }

        let password = env["CODEXIOS_SIM_AUTO_SSH_PASS"]
        let keyPemFromPath: String? = env["CODEXIOS_SIM_AUTO_SSH_KEY_PATH"].flatMap { path in
            guard !path.isEmpty else { return nil }
            return try? String(contentsOfFile: path, encoding: .utf8)
        }
        let keyPemFromBase64: String? = env["CODEXIOS_SIM_AUTO_SSH_KEY_B64"].flatMap { encoded in
            guard !encoded.isEmpty, let data = Data(base64Encoded: encoded) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        let keyPem = keyPemFromBase64 ?? keyPemFromPath

        let credential: SavedSSHCredential
        let authMethod: String
        if let keyPem, !keyPem.isEmpty {
            credential = SavedSSHCredential(
                username: user,
                method: .key,
                password: nil,
                privateKey: keyPem,
                passphrase: env["CODEXIOS_SIM_AUTO_SSH_PASSPHRASE"],
                unlockMacosKeychain: false
            )
            authMethod = "key"
        } else if let password, !password.isEmpty {
            credential = SavedSSHCredential(
                username: user,
                method: .password,
                password: password,
                privateKey: nil,
                passphrase: nil,
                unlockMacosKeychain: false
            )
            authMethod = "password"
        } else {
            LLog.warn("debug.auto-ssh", "auto SSH requested without password or key", fields: ["host": host])
            return nil
        }

        do {
            try SSHCredentialStore.shared.save(credential, host: host, port: 22)
        } catch {
            LLog.error("debug.auto-ssh", "failed to save auto SSH credential", error: error, fields: ["host": host])
            return nil
        }

        let serverId = "auto-ssh-\(host)"
        let server = DiscoveredServer(
            id: serverId,
            name: host,
            hostname: host,
            port: nil,
            sshPort: 22,
            source: .ssh,
            hasCodexServer: false,
            sshPortForwardingEnabled: false,
            preferredConnectionMode: .ssh
        )
        SavedServerStore.remember(server.withConnectionPreference(.ssh))
        LLog.info("debug.auto-ssh", "seeded saved SSH server from launch environment", fields: [
            "serverId": serverId,
            "host": host,
            "authMethod": authMethod
        ])
        return serverId
    }
}
#endif
