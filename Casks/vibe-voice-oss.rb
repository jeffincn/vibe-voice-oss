cask "vibe-voice-oss" do
  version "0.9.1"
  sha256 "72dd8e265dbb30ef592efbea2777b7ba380d867e21ff322cef64d8e302eef5a8"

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
