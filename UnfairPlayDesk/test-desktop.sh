#!/bin/zsh
set -eu
cd -- "${0:A:h}"
source ./build-config.sh
APP="${1:-$DESK_APP}"
desk_verify_app "$APP"
desk_swift_preflight
xcrun swiftc "${DESK_SWIFT[@]}" -D DESK_TESTING Sources/{StorefrontRegions,DownloadCatalog,Core,Jobs,TaskDiagnostic,DownloadedIPA,IPAStatus,IPAFolderScan,IPAReportData,UpdateChecker,SessionKeyChannel,Runner,AccountStore,DeviceSyncModel}.swift Tests/DesktopRegression.swift -o build/DesktopRegression
DESK_WORKER="$APP/Contents/Resources/Tools/worker" ./build/DesktopRegression
