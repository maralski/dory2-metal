class Dory2Metal < Formula
  desc "Run NVIDIA Nemotron-Labs Dory2.0-4B on the GPU of Apple silicon Macs"
  homepage "https://github.com/maralski/dory2-metal"
  url "https://github.com/maralski/dory2-metal/releases/download/v0.1.0/dory2-metal-0.1.0-macos-arm64.zip"
  sha256 "a29e35428c2b74e17c0919f125c0294da42e6e350f23c4d40b706957b29f4ab8"
  license "Apache-2.0"

  depends_on arch: :arm64
  depends_on macos: :sonoma

  def install
    bin.install "dory"
  end

  service do
    run [opt_bin/"dory", "serve"]
    keep_alive crashed: true
    log_path var/"log/dory2-metal.log"
    error_log_path var/"log/dory2-metal.log"
  end

  def caveats
    <<~EOS
      The model is downloaded separately (8.2 GB, of which 4 GB stay):
        dory pull
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/dory --version")
  end
end
