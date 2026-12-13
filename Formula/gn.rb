class Gn < Formula
  desc "GN is a meta-build system that generates build files for Ninja."
  homepage "https://gn.googlesource.com/gn"
  head "https://gn.googlesource.com/gn.git", branch: "main"

  depends_on "lld" => :build
  depends_on "llvm" => :build
  depends_on "ninja" => :build
  depends_on "python@3.14" => :build

  def install
    ENV["CXX"] = "#{Formula["llvm"].opt_bin}/clang++"
    ENV["AR"] = "#{Formula["llvm"].opt_bin}/llvm-ar"
    macosx_deployment_target = MacOS.full_version.to_s
    ENV["MACOSX_DEPLOYMENT_TARGET"] = macosx_deployment_target
    # build/gen.py passes CFLAGS to C++ compiles as well, so CXXFLAGS would only duplicate these.
    ENV.append "CFLAGS", "-I#{Formula["llvm"].opt_include} -D_LIBCPP_DISABLE_AVAILABILITY"
    ENV.append "LDFLAGS", "-L#{Formula["llvm"].opt_lib} -L#{Formula["llvm"].opt_lib}/c++ -L#{Formula["llvm"].opt_lib}/unwind -lunwind --ld-path=#{Formula["lld"].opt_bin}/ld64.lld"

    # build/gen.py appends its own -mmacosx-version-min after CFLAGS and LDFLAGS, and the last one wins,
    # so the deployment target has to be replaced there.
    inreplace "build/gen.py", /-mmacosx-version-min=[\d.]+/, "-mmacosx-version-min=#{macosx_deployment_target}"

    # llvm-project/llvm supported --icf=all flag
    inreplace "build/gen.py", /(if options.use_icf) and not platform.is_darwin\(\):/, "\\1:"

    args = %W[
      --platform=darwin 
      --host=darwin 
      --use-lto 
      --use-icf 
    ]
    system "#{Formula["python@3.14"].bin}/python3.14", "build/gen.py", *args
    system "#{Formula["ninja"].opt_prefix}/bin/ninja", "-v", "-C", "out", "gn"

    bin.install "out/gn" => "gn"
    lib.install "out/libgn_lib.a" => "gn_lib.a"
  end
end
