import Foundation

struct CatalogDefinition {
    var id: String
    var name: String
    var categoryKey: String
    /// Paths relative to the home directory. Files or directories.
    var relativePaths: [String]
    var kind: ItemKind = .standard
}

/// Built-in scan rules. SSH keys, GPG, cloud credentials and token files are
/// deliberately absent here and additionally blocked by `PathSafety`.
///
/// Directory-based tools are backed up as whole folders (empty subdirectories
/// included). Editors remain selective: settings, profiles, snippets and the
/// extension manifest are included, but extension binaries/workspace caches
/// are not recursively archived.
enum Catalog {
    static let categoryOrder: [String] = [
        "cat.input", "cat.shell", "cat.terminal", "cat.editor", "cat.dev",
        "cat.env", "cat.tools", "cat.custom",
    ]

    /// Compatibility entry point for callers that do not inject a home.
    static var definitions: [CatalogDefinition] {
        definitions(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// Adds XDG_CONFIG_HOME/ZDOTDIR variants only when those environment paths
    /// are absolute, remain inside the injected home (including real paths),
    /// and do not traverse a sensitive location.
    static func definitions(
        home: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [CatalogDefinition] {
        var result = baseDefinitions
        if let xdgRoot = safeConfigurationRoot(
            environment["XDG_CONFIG_HOME"], home: home), xdgRoot != ".config" {
            for index in result.indices {
                var paths = result[index].relativePaths
                for path in result[index].relativePaths where path.hasPrefix(".config/") {
                    let variant = join(xdgRoot, String(path.dropFirst(".config/".count)))
                    if !paths.contains(variant) { paths.append(variant) }
                }
                result[index].relativePaths = paths
            }
        }

        if let zdotdir = safeConfigurationRoot(environment["ZDOTDIR"], home: home) {
            let startupFiles = [".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout"]
            if let index = result.firstIndex(where: { $0.id == "zsh" }) {
                var paths = result[index].relativePaths
                for file in startupFiles {
                    let variant = join(zdotdir, file)
                    if !paths.contains(variant) { paths.append(variant) }
                }
                result[index].relativePaths = paths
            }
        }
        return result
    }

    private static func join(_ root: String, _ child: String) -> String {
        root.isEmpty ? child : root + "/" + child
    }

    private static func safeConfigurationRoot(_ raw: String?, home: URL) -> String? {
        guard let raw, !raw.isEmpty, !raw.utf8.contains(0), raw.hasPrefix("/") else {
            return nil
        }
        let home = home.standardizedFileURL
        let candidate = URL(fileURLWithPath: raw).standardizedFileURL
        guard PathSafety.isContained(candidate, in: home),
              PathSafety.isReallyContained(candidate, in: home),
              !PathSafety.isSensitive(path: candidate.path),
              !PathSafety.isSensitive(path: candidate.resolvingSymlinksInPath().path),
              let relative = PathSafety.relativePath(of: candidate, to: home) else {
            return nil
        }
        if !relative.isEmpty {
            guard (try? PathSafety.validatedRelativePath(relative)) != nil else { return nil }
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
           !isDirectory.boolValue {
            return nil
        }
        return relative
    }

    private static let baseDefinitions: [CatalogDefinition] = [
        // Input method (handled specially via the official Rime sync snapshot)
        CatalogDefinition(id: "rime", name: "Rime（鼠须管）", categoryKey: "cat.input",
                          relativePaths: [RimeSupport.rimeRelativePath], kind: .rime),

        // Shells
        CatalogDefinition(id: "fish", name: "fish", categoryKey: "cat.shell",
                          relativePaths: [".config/fish"]),
        CatalogDefinition(id: "zsh", name: "zsh", categoryKey: "cat.shell",
                          relativePaths: [".zshrc", ".zprofile", ".zshenv",
                                          ".zlogin", ".zlogout", ".config/zsh"]),
        CatalogDefinition(id: "bash", name: "bash", categoryKey: "cat.shell",
                          relativePaths: [".bashrc", ".bash_profile", ".profile",
                                          ".bashrc.d"]),
        CatalogDefinition(id: "nushell", name: "Nushell", categoryKey: "cat.shell",
                          relativePaths: ["Library/Application Support/nushell", ".config/nushell"]),
        CatalogDefinition(id: "starship", name: "Starship", categoryKey: "cat.shell",
                          relativePaths: [".config/starship.toml"]),
        CatalogDefinition(id: "atuin", name: "Atuin", categoryKey: "cat.shell",
                          relativePaths: [".config/atuin"]),

        // Terminals
        CatalogDefinition(id: "ghostty", name: "Ghostty", categoryKey: "cat.terminal",
                          relativePaths: ["Library/Application Support/com.mitchellh.ghostty",
                                          ".config/ghostty"]),
        CatalogDefinition(id: "kitty", name: "kitty", categoryKey: "cat.terminal",
                          relativePaths: [".config/kitty"]),
        CatalogDefinition(id: "alacritty", name: "Alacritty", categoryKey: "cat.terminal",
                          relativePaths: [".config/alacritty", ".alacritty.toml"]),
        CatalogDefinition(id: "wezterm", name: "WezTerm", categoryKey: "cat.terminal",
                          relativePaths: [".config/wezterm", ".wezterm.lua"]),
        CatalogDefinition(id: "tmux", name: "tmux", categoryKey: "cat.terminal",
                          relativePaths: [".tmux.conf", ".config/tmux", ".tmux/plugins"]),
        CatalogDefinition(id: "zellij", name: "Zellij", categoryKey: "cat.terminal",
                          relativePaths: [".config/zellij"]),

        // Editors
        CatalogDefinition(id: "helix", name: "Helix", categoryKey: "cat.editor",
                          relativePaths: [".config/helix"]),
        CatalogDefinition(id: "neovim", name: "Neovim", categoryKey: "cat.editor",
                          relativePaths: [".config/nvim"]),
        CatalogDefinition(id: "vim", name: "Vim", categoryKey: "cat.editor",
                          relativePaths: [".vimrc", ".vim"]),
        CatalogDefinition(id: "vscode", name: "VS Code", categoryKey: "cat.editor",
                          relativePaths: [
                              "Library/Application Support/Code/User/settings.json",
                              "Library/Application Support/Code/User/keybindings.json",
                              "Library/Application Support/Code/User/snippets",
                              "Library/Application Support/Code/User/profiles",
                              ".vscode/extensions/extensions.json",
                          ]),
        CatalogDefinition(id: "zed", name: "Zed", categoryKey: "cat.editor",
                          relativePaths: [".config/zed"]),
        CatalogDefinition(id: "cursor", name: "Cursor", categoryKey: "cat.editor",
                          relativePaths: [
                              "Library/Application Support/Cursor/User/settings.json",
                              "Library/Application Support/Cursor/User/keybindings.json",
                              "Library/Application Support/Cursor/User/snippets",
                              "Library/Application Support/Cursor/User/profiles",
                              ".cursor/extensions/extensions.json",
                          ]),
        CatalogDefinition(id: "sublime", name: "Sublime Text", categoryKey: "cat.editor",
                          relativePaths: ["Library/Application Support/Sublime Text/Packages/User"]),

        // Development tools
        CatalogDefinition(id: "git", name: "Git", categoryKey: "cat.dev",
                          relativePaths: [".gitconfig", ".config/git"]),
        CatalogDefinition(id: "lazygit", name: "lazygit", categoryKey: "cat.dev",
                          relativePaths: [".config/lazygit", "Library/Application Support/lazygit"]),
        CatalogDefinition(id: "gitui", name: "gitui", categoryKey: "cat.dev",
                          relativePaths: [".config/gitui"]),
        // Credential-bearing files among these are backed up redacted; pure
        // credential files are excluded by PathSafety.
        CatalogDefinition(id: "node", name: "Node (npm / yarn / pnpm / Bun)",
                          categoryKey: "cat.dev",
                          relativePaths: [".npmrc", ".yarnrc.yml", ".yarnrc",
                                          ".config/pnpm/rc", "Library/Preferences/pnpm/rc",
                                          ".bunfig.toml", ".config/bun/bunfig.toml"]),
        CatalogDefinition(id: "python", name: "Python (pip / conda / uv / Poetry)",
                          categoryKey: "cat.dev",
                          relativePaths: [".config/pip/pip.conf", ".pip/pip.conf",
                                          "Library/Application Support/pip/pip.conf",
                                          ".condarc", ".config/uv/uv.toml",
                                          ".config/pypoetry/config.toml",
                                          "Library/Application Support/pypoetry"]),
        CatalogDefinition(id: "java", name: "Java (Gradle / Maven)",
                          categoryKey: "cat.dev",
                          relativePaths: [".gradle/gradle.properties", ".gradle/init.d",
                                          ".m2/settings.xml"]),
        CatalogDefinition(id: "ruby", name: "Ruby (gem / Bundler)",
                          categoryKey: "cat.dev",
                          relativePaths: [".gemrc", ".bundle/config"]),
        CatalogDefinition(id: "php", name: "PHP (Composer)",
                          categoryKey: "cat.dev",
                          relativePaths: [".config/composer/config.json"]),
        CatalogDefinition(id: "docker", name: "Docker", categoryKey: "cat.dev",
                          relativePaths: [".docker/config.json", ".docker/contexts/meta"]),
        CatalogDefinition(id: "gh", name: "GitHub CLI", categoryKey: "cat.dev",
                          relativePaths: [".config/gh/config.yml"]),
        CatalogDefinition(id: "homebrew", name: "Homebrew (Brewfile)",
                          categoryKey: "cat.dev",
                          relativePaths: ["Brewfile", ".Brewfile"]),

        // Environment variables / toolchain environment files.
        CatalogDefinition(id: "go-env", name: "Go 环境 (go env)", categoryKey: "cat.env",
                          relativePaths: ["Library/Application Support/go/env",
                                          ".config/go/env"]),
        CatalogDefinition(id: "direnv", name: "direnv", categoryKey: "cat.env",
                          relativePaths: [".config/direnv"]),
        CatalogDefinition(id: "mise", name: "mise", categoryKey: "cat.env",
                          relativePaths: [".config/mise"]),
        CatalogDefinition(id: "cargo", name: "Cargo 配置", categoryKey: "cat.env",
                          relativePaths: [".cargo/config.toml", ".cargo/config"]),
        CatalogDefinition(id: "rustup", name: "rustup", categoryKey: "cat.env",
                          relativePaths: [".rustup/settings.toml"]),
        CatalogDefinition(id: "asdf", name: "asdf", categoryKey: "cat.env",
                          relativePaths: [".tool-versions", ".asdfrc"]),

        // Other tools
        CatalogDefinition(id: "yazi", name: "Yazi", categoryKey: "cat.tools",
                          relativePaths: [".config/yazi"]),
        CatalogDefinition(id: "btop", name: "btop", categoryKey: "cat.tools",
                          relativePaths: [".config/btop"]),
        CatalogDefinition(id: "bat", name: "bat", categoryKey: "cat.tools",
                          relativePaths: [".config/bat"]),
        CatalogDefinition(id: "mpv", name: "mpv", categoryKey: "cat.tools",
                          relativePaths: [".config/mpv"]),
        CatalogDefinition(id: "karabiner", name: "Karabiner-Elements", categoryKey: "cat.tools",
                          relativePaths: [".config/karabiner"]),
        CatalogDefinition(id: "hammerspoon", name: "Hammerspoon", categoryKey: "cat.tools",
                          relativePaths: [".hammerspoon"]),
        CatalogDefinition(id: "aerospace", name: "AeroSpace", categoryKey: "cat.tools",
                          relativePaths: [".config/aerospace", ".aerospace.toml"]),
    ]
}
