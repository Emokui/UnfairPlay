#!/bin/zsh
set -eu
cd -- "${0:A:h}"
source ./build-config.sh
if [[ "${1:-}" == --native-trash ]]; then
  desk_swift_preflight
  xcrun swiftc "$DESK_SWIFT[@]" -D DESK_TESTING -D DESK_NATIVE_TRASH Sources/*.swift Tests/NativeTrashRegression.swift \
    -o build/NativeTrashRegression -framework SwiftUI -framework AppKit -framework Security
  exec ./build/NativeTrashRegression
fi
if [[ "${1:-}" == --source-only ]]; then
  worker="$PWD/build/desktop-test-worker"
  clang -mmacosx-version-min=14.0 -Wall -Wextra -Werror Sources/worker.c -o "$worker"
else
  APP="${1:-$DESK_APP}"
  desk_verify_app "$APP"
  worker="$APP/Contents/Resources/Tools/worker"
fi
desk_swift_preflight
if [[ "${1:-}" == --source-only ]]; then
  xcrun swiftc "${DESK_SWIFT[@]}" -typecheck Sources/*.swift
fi
binary=build/DesktopRegression
if [[ "${DESK_TSAN:-0}" == 1 ]]; then
  DESK_SWIFT+=(-sanitize=thread -Xfrontend -enable-actor-data-race-checks)
  binary=build/DesktopRegression-tsan
fi
xcrun swiftc "${DESK_SWIFT[@]}" -D DESK_TESTING Sources/{StorefrontRegions,DownloadCatalog,Core,Jobs,TaskDiagnostic,DownloadedIPA,IPAStatus,IPAFolderScan,IPAReportData,UpdateChecker,SessionKeyChannel,Runner,AccountStore,DeviceSyncModel,IPAListModel,DeviceIPALibrary,FileActions,DeviceUSBMonitor}.swift Tests/{DesktopRegression,ReviewRegression,ConcurrencyRegression,ReviewFixes}.swift -o "$binary"
DESK_WORKER="$worker" "./$binary"

# Run the SwiftUI window-state scenarios with local fixtures and no live services.
interactions="$binary-interactions"
xcrun swiftc "$DESK_SWIFT[@]" -D DESK_TESTING Sources/*.swift Tests/{InteractionRegression,Review90Regression,Review91Regression,Review92Regression}.swift -o "$interactions" -framework SwiftUI -framework AppKit -framework Security
DESK_WORKER="$worker" "./$interactions"
