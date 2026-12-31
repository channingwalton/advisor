import Foundation

/// The keys that a sidecar process gets in its environment.
enum ProviderKeys {
    /// Each variable that can carry a key. A launch removes them all from the
    /// inherited environment before it adds the selected ones.
    static let variables = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", endpoint, exa]
    /// Read by sidecar/src/providers.ts.
    static let endpoint = "ADVISOR_ENDPOINT_API_KEY"
    static let exa = "ADVISOR_EXA_API_KEY"

    /// The active provider's keys, and no other provider's. Claude and Codex
    /// get one in "API key" mode only: without it, the SDKs use their CLI
    /// login. An OpenAI-compatible server has no login, so `authMode` does not
    /// apply to it: it gets its key when one is stored, and the Exa key when
    /// web search is on.
    static func environment(for config: AdvisorConfig, readKey: (Keychain.Key) -> String?) -> [String: String] {
        var keys: [String: String] = [:]
        switch config.provider {
        case AgentProvider.openAICompatible:
            keys[endpoint] = readKey(.endpoint)
            if config.webSearch { keys[exa] = readKey(.exa) }
        case "codex":
            if config.authMode == "apiKey" { keys["OPENAI_API_KEY"] = readKey(.openai) }
        default:
            if config.authMode == "apiKey" { keys["ANTHROPIC_API_KEY"] = readKey(.anthropic) }
        }
        return keys
    }
}

/// Prepares a process that runs one of the sidecar's scripts with Node.
enum NodeLaunch {
    static func prepare(
        _ p: Process, script: String, environment: [String: String], keys: [String: String]
    ) {
        var env = environment
        for name in ProviderKeys.variables { env[name] = nil }
        env["ADVISOR_CHILD_API_KEY"] = nil
        env["ADVISOR_CHILD_API_KEY_NAME"] = nil
        for (name, key) in keys { env[name] = key }
        if let node = AppResources.bundledNode {
            // Packaged app: run the bundled Node directly; no system Node needed.
            // Child processes the Agent SDK spawns reuse this via process.execPath.
            p.executableURL = URL(fileURLWithPath: node)
            p.arguments = [script]
            let nodeDir = URL(fileURLWithPath: node).deletingLastPathComponent().path
            env["PATH"] = nodeDir + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        } else {
            // The login profile supplies Node's PATH but may also export the
            // providers' API keys. Restore the selected authentication after it
            // runs, without putting a secret in command arguments or the NDJSON
            // protocol. No profile exports Advisor's own two variables.
            if let (name, key) = keys.first(where: { !$0.key.hasPrefix("ADVISOR_") }) {
                env["ADVISOR_CHILD_API_KEY_NAME"] = name
                env["ADVISOR_CHILD_API_KEY"] = key
            }
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", """
                unset ANTHROPIC_API_KEY OPENAI_API_KEY
                if [[ -n "$ADVISOR_CHILD_API_KEY_NAME" ]]; then
                    export "$ADVISOR_CHILD_API_KEY_NAME=$ADVISOR_CHILD_API_KEY"
                fi
                unset ADVISOR_CHILD_API_KEY ADVISOR_CHILD_API_KEY_NAME
                exec node \(script)
                """]
        }
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: AppResources.sidecarDir)
    }
}
