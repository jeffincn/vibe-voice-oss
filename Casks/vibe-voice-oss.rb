cask "vibe-voice-oss" do
  version "0.9.5"
  sha256 "ca5b47ec9e68d268dd513dcd89d597228dcb9939bcd8f94b5909f2f95f84876b"

  url "https://github.com/jeffincn/vibe-voice-oss/releases/download/v#{version}/Linghan-v#{version}.zip"
  name "Linghan"
  name "灵翰"
  desc "Menu bar dictation with on-device speech recognition"
  homepage "https://github.com/jeffincn/vibe-voice-oss"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "Linghan.app"

  caveats <<~EOS
    This cask installs Linghan dictation. Allow Microphone to record and
    Accessibility for automatic insertion. The app is not notarized.

    To register the Pinyin input source, install the separate
    Linghan-InputMethod-v#{version}.pkg from the same GitHub release.
    The installer package is unsigned.
  EOS
end
