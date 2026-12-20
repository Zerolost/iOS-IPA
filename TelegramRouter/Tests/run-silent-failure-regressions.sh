#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
BIN=$(mktemp "${TMPDIR:-/tmp}/silent-failure-regressions.XXXXXX")
trap 'rm -f "$BIN"' EXIT INT TERM

swiftc -swift-version 5 -parse-as-library -Onone \
  Sources/Models/JSONValue.swift \
  Sources/Models/Config.swift \
  Sources/Models/TGModels.swift \
  Sources/Services/Persona.swift \
  Sources/Services/AIClassifier.swift \
  Sources/Services/MessageRouter.swift \
  Sources/Services/FileDeliveryPolicy.swift \
  Sources/Services/DeliveryReceiptPolicy.swift \
  Sources/Services/WatcherDeliveryPolicy.swift \
  Sources/Services/TelegramAPI.swift \
  Sources/Services/RouterPackJSON.swift \
  Sources/Services/RouterPackSchema.swift \
  Sources/Services/RouterPackImport.swift \
  Sources/Services/RouterPackRuntimeModels.swift \
  Sources/Services/RouterPackRuntimeConfiguration.swift \
  Sources/Services/RouterPackRuntimeFormatting.swift \
  Sources/Services/RouterPackRuntimeStorage.swift \
  Sources/Services/RouterPackRuntime.swift \
  Tests/SilentFailureRegressionHarness.swift \
  -o "$BIN"
"$BIN"
