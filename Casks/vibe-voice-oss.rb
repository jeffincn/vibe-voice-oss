cask "vibe-voice-oss" do
  version "0.9.0"
  sha256 "9ce8fb692f525713a7c016f9e77ae63b485ea6b80d8cfb39070b3c62dd012d0c"

  url "https://github.com/jeffincn/vibe-voice-oss/releases/download/v#{version}/Linghan-v#{version}.zip"
  name "Linghan"
  name "灵翰"
  desc "Menu bar dictation with on-device speech recognition"
  homepage "https://github.com/jeffincn/vibe-voice-oss"

  depends_on macos: ">= :sequoia"
  depends_on arch: :arm64

  app "Linghan.app"

  caveats <<~EOS
    This cask installs Linghan dictation. Allow Microphone to record and
    Accessibility for automatic insertion. The app is not notarized.

    To register the Pinyin input source, install the separate
    Linghan-InputMethod-v#{version}.pkg from the same GitHub release.
    The installer package is unsigned.
  EOS
end
