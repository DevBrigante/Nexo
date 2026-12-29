import Foundation
@testable import NexoService
import Testing

@Suite struct LocalFilePolicyTests {
    @Test func names() {
        let denied = [
            ".ENV.example", "app.env.local", "APP.ÉNV.TEST", ".envrc", ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".netrc", "_netrc",
            ".npmrc", ".pypirc", ".yarnrc.yml", ".git-credentials", ".vault-token", "kubeconfig", "id_rsa.pub", "id_dsa",
            "id_ecdsa", "id_ed25519", "google-services.json", "GoogleService-Info.plist", ".git", ".gitmodules",
            ".gitattributes", ".ÉnV", ".g\u{200c}it", ".ｇit", ".git. ", "a\n", "a\t", "a\u{202e}", "..", ".", "",
            "node_modules", "__pycache__", ".build", "DerivedData", ".cache", ".gradle", ".next", ".turbo", ".DS_Store",
        ]
        for name in denied { #expect(!LocalFilePolicy.allows("a/\(name)/b.swift", tracked: true)) }
        for name in ["service_account-prod.swift", "prod.ENV", "app.env.local", ".npmrc", "GoogleService-Info.plist", "tokens.json"] {
            for suffix in ["", ".swp", ".swo", ".orig", ".old", ".tmp", ".0123", ".bak.1~"] {
                #expect(!LocalFilePolicy.allows(name + suffix, tracked: true))
            }
        }
        for ext in ["pem", "key", "p8", "p12", "pfx", "ppk", "jks", "keystore", "keychain-db", "kdbx", "gpg", "mobileprovision"] {
            for end in ["", ".bak", "~", ".txt"] {
                #expect(!LocalFilePolicy.allows("x.\(ext)\(end)", tracked: true))
            }
        }
        for name in ["build", "dist", "out", "target", "coverage"] {
            #expect(!LocalFilePolicy.allows("\(name)/a", tracked: false))
            #expect(LocalFilePolicy.allows("\(name)/a", tracked: true))
        }
        for word in [
            "credential", "credentials", "credenciais", "secret", "secrets", "segredo", "segredos", "password", "passwords",
            "senha", "senhas", "token", "tokens", "apikey", "service-account",
        ] {
            for ext in ["", ".json", ".yml", ".yaml", ".toml", ".ini", ".cfg", ".conf", ".properties", ".plist", ".xml", ".csv", ".txt"] {
                #expect(!LocalFilePolicy.allows("a_\(word)\(ext)", tracked: true))
                #expect(!LocalFilePolicy.allows("\(word)/a\(ext)", tracked: false))
            }
        }
        for name in ["Tokens.swift", "Auth.swift", "tokenizer.txt", "a.keynote", "a/-b ;\".md", "a/:(glob)*", "açaí"] {
            #expect(LocalFilePolicy.allows(name, tracked: false))
        }
    }

    @Test func content() {
        for (start, length) in [("AK" + "IA", 16), ("ghp_", 36), ("gho_", 36), ("ghs_", 36), ("sk-", 20)] {
            let marker = start + String(repeating: "A", count: length)
            #expect(LocalFilePolicy.containsSecret(Data(marker.utf8)))
            #expect(!LocalFilePolicy.containsSecret(Data(("a" + marker).utf8)))
            #expect(LocalFilePolicy.containsSecret(Data((":" + marker).utf8)))
            #expect(!LocalFilePolicy.containsSecret(Data(marker.dropLast().utf8)))
        }
        for marker in ["-----BEGIN " + "RSA PRIVATE KEY-----", "github_pat_", "xoxa-", "xoxb-", "xoxp-", "xoxr-", "xoxs-"] {
            #expect(LocalFilePolicy.containsSecret(Data(marker.utf8)))
        }
        for text in ["task-list-item-checkbox-container", "2xoxp-", "Axoxs-"] {
            #expect(!LocalFilePolicy.containsSecret(Data(text.utf8)))
        }
        #expect(!LocalFilePolicy.containsSecret(Data("senha = sample".utf8)))
    }
}
