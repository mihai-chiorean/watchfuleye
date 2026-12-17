# WebRTC.xcframework (not in the repository)

The app links Google's WebRTC as `Vendor/WebRTC.xcframework`. The framework is
not committed: it is about 23 MB of binaries, and you should build it yourself
from a WebRTC revision you trust. `.gitignore` keeps it out of commits.

The app was developed against a framework built from the upstream WebRTC source
tree (not a third-party package wrapper), with these inputs:

- WebRTC revision: `573c5c6224a4299603d510c0dd8e572cf0a635aa`
- depot_tools revision: `8be1125f74ccca1e2a0823d6f92bcec92f0fd65b`
- iOS deployment target: 17.0
- architectures: device arm64, simulator arm64 (no x86_64 simulator slice,
  so Intel Macs can build for devices only)
- configuration: release
- Xcode 26.6 (17F113), iOS SDK 26.5
- built with `tools_webrtc/ios/build_ios_libs.py`

## Build it

Follow the upstream instructions to install depot_tools and fetch the source
(<https://webrtc.github.io/webrtc-org/native-code/ios/>), check out the
revision above, run `gclient sync`, then from the `src` directory:

```sh
python3 tools_webrtc/ios/build_ios_libs.py \
  --build_config release \
  --arch device:arm64 simulator:arm64 \
  --deployment-target 17.0 \
  -o out_ios
```

Copy `out_ios/WebRTC.xcframework` to `ios/SEVLabeler/Vendor/WebRTC.xcframework`.
The generated dSYMs are not needed by the app. Keep the generated
`WebRTC.xcframework/LICENSE.md`: it carries the license notices for WebRTC and
the third-party code compiled into it.

GN arguments common to both slices of the reference build:

```text
target_os="ios"
ios_enable_code_signing=false
is_component_build=false
rtc_include_tests=false
is_debug=false
target_cpu="arm64"
ios_deployment_target="17.0"
rtc_libvpx_build_vp9=false
use_lld=true
rtc_enable_objc_symbol_export=true
use_siso=true
enable_dsyms=true
enable_stripping=true
```

`target_environment` is `device` for the iPhone slice and `simulator` for the
simulator slice.

## Check it

```sh
./Vendor/verify.sh
```

`verify.sh` (macOS: it uses `shasum` and `plutil`) checks that both slices,
the manifest and `LICENSE.md` are present. It also compares each binary with
the SHA-256 of the reference build:

- device arm64: `e5b47864fe95f3b08590f89b80c061705e64156e62e0f23b0a56423feb3d8fdc`
- simulator arm64: `9ce81d8178be8c7e0716811eeb80c4ea93d661935c32bcc4076277538fca965f`

WebRTC builds are not bit-for-bit reproducible across machines and toolchains,
so a framework you build will usually have different hashes. In that case run
`SKIP_HASH=1 ./Vendor/verify.sh` to check only the structure.

## License

WebRTC is BSD-3-Clause. The framework also compiles in third-party code under
their own permissive licenses (among them abseil-cpp, BoringSSL, dav1d, libaom,
libc++, libsrtp, libvpx, libyuv, opus, perfetto, protobuf, rnnoise); the
generated `LICENSE.md` lists every one with its full text. None of them is
GPL or AGPL.
