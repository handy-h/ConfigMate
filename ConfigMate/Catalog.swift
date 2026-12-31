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
/// included). A few editors are selective on purpose: VS Code / Cursor only
/// take settings + keybindings + snippets (workspaceStorage etc. are huge
/// caches), Sublime Text only Packages/User.
enum Catalog {
    static let categoryOrder: [String] = [
        "cat.input", "cat.shell", "cat.terminal", "cat.editor", "cat.dev",
        "cat.env", "cat.tools", "cat.custom",
    ]

    static let definitions: [CatalogDefinition] = [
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
                          relativePaths: [".tmux.conf", ".config/tmux"]),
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
                          ]),
        CatalogDefinition(id: "zed", name: "Zed", categoryKey: "cat.editor",
                          relativePaths: [".config/zed"]),
        CatalogDefinition(id: "cursor", name: "Cursor", categoryKey: "cat.editor",
                          relativePaths: [
                              "Library/Application Support/Cursor/User/settings.json",
                              "Library/Application Support/Cursor/User/keybindings.json",
                              "Library/Application Support/Cursor/User/snippets",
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
        // Development tool settings, so a new machine works right after
        // installing the tools. Credential-bearing files among these are
        // backed up redacted (see Redaction); pure-credential configs
        // (.kube/config, .aws/, .config/gcloud/, .azure/) are not collected.
        CatalogDefinition(id: "node", name: "Node (npm / yarn / pnpm / Bun)",
                          categoryKey: "cat.dev",
                          relativePaths: [".npmrc", ".yarnrc.yml", ".yarnrc",
                                          ".config/pnpm/rc", ".bunfig.toml",
                                          ".config/bun/bunfig.toml"]),
        CatalogDefinition(id: "python", name: "Python (pip / conda / uv / Poetry)",
                          categoryKey: "cat.dev",
                          relativePaths: [".config/pip/pip.conf", ".pip/pip.conf",
                                          ".condarc", ".config/uv/uv.toml",
                                          ".config/pypoetry/config.toml"]),
        CatalogDefinition(id: "java", name: "Java (Gradle / Maven)",
                          categoryKey: "cat.dev",
                          relativePaths: [".gradle/gradle.properties",
                                          ".m2/settings.xml"]),
        CatalogDefinition(id: "ruby", name: "Ruby (gem / Bundler)",
                          categoryKey: "cat.dev",
                          relativePaths: [".gemrc", ".bundle/config"]),
        CatalogDefinition(id: "php", name: "PHP (Composer)",
                          categoryKey: "cat.dev",
                          relativePaths: [".config/composer/config.json"]),
        CatalogDefinition(id: "docker", name: "Docker", categoryKey: "cat.dev",
                          relativePaths: [".docker/config.json"]),
        CatalogDefinition(id: "gh", name: "GitHub CLI", categoryKey: "cat.dev",
                          relativePaths: [".config/gh/config.yml"]),
        CatalogDefinition(id: "homebrew", name: "Homebrew (Brewfile)",
                          categoryKey: "cat.dev",
                          relativePaths: ["Brewfile", ".Brewfile"]),

        // Environment variables / toolchain environment files. Shell variables
        // themselves live in the zsh/fish/bash items above; these are the
        // per-tool environment files. Never any credentials or telemetry.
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
