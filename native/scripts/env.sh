# Use Xcode on macOS and the pinned Linux toolchain for package tests.
if [[ $(uname -s) == Darwin ]]; then
  export MACOSX_DEPLOYMENT_TARGET=27.0
  return 0
fi
# Fixed official Debian 13 x86_64 tarball installation.
eros_swift_bin="$HOME/.local/opt/swift-6.4.2-RELEASE-debian13/usr/bin"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac
case ":$PATH:" in
  *":$eros_swift_bin:"*) ;;
  *) export PATH="$eros_swift_bin:$PATH" ;;
esac
unset eros_swift_bin
