# Homebrew cask for OllamaBar. This repo doubles as its own tap:
#   brew tap hansraj316/ollamabar https://github.com/hansraj316/OllamaBar
#   brew install --cask ollamabar
# The release workflow updates version and sha256 on every release.
cask "ollamabar" do
  version "3.1.0"
  sha256 "cb1d902af75b9a7a4733b76c5417384cfe1afc0e3eba2eefad77bf9fd316f36f"

  url "https://github.com/hansraj316/OllamaBar/releases/download/v#{version}/OllamaBar.zip"
  name "OllamaBar"
  desc "Menu bar token tracker, budget guard and proxy for Ollama"
  homepage "https://github.com/hansraj316/OllamaBar"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "OllamaBar.app"

  uninstall quit: "com.ollamabar.OllamaBar"

  zap trash: [
    "~/Library/Application Support/OllamaBar",
    "~/Library/Preferences/com.ollamabar.OllamaBar.plist",
  ]

  caveats <<~EOS
    Point your Ollama clients at http://127.0.0.1:11435 instead of :11434.

    If macOS says OllamaBar "cannot be verified", the build you installed is not
    notarised. Open System Settings → Privacy & Security and click "Open Anyway".
  EOS
end
