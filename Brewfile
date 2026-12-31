# Install the herdofmacs dependencies with `make deps`.

tap "dotsecenv/tap"

# Unattended updates (`herd run update` runs topgrade)
brew "topgrade"

# Telegram credentials are read through dotsecenv from a GnuPG keyring
brew "gnupg"
cask "dotsecenv/tap/dotsecenv"

# Agent sessions (/claude_session, /codex_session) run in tmux
brew "tmux"

# `make lint`
brew "shellcheck"

# `make test`: XCTest ships only with Xcode (the Command Line Tools have
# no macOS XCTest). `make deps` installs Xcode with xcodes from Apple's
# developer downloads (Apple ID, 2FA and sudo); aria2 speeds that up.
brew "xcodes"
brew "aria2"
