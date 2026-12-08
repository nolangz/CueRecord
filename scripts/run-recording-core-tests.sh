#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/cuerecord-recording-core-tests"

xcrun swiftc \
  "$ROOT/CueRecord/Storage/CueRecordPathPolicy.swift" \
  "$ROOT/CueRecord/Storage/CueRecordProjectManifest.swift" \
  "$ROOT/CueRecord/Storage/CueRecordProjectStore.swift" \
  "$ROOT/CueRecord/Storage/CueRecordVaultRepairer.swift" \
  "$ROOT/CueRecord/Teleprompter/CueTextTokenizer.swift" \
  "$ROOT/CueRecord/Teleprompter/SpeechTrackingMatcher.swift" \
  "$ROOT/CueRecord/Recording/Models/RecordingEditDecision.swift" \
  "$ROOT/CueRecord/Recording/Models/RecordingState.swift" \
  "$ROOT/CueRecord/Recording/Core/Recording/ResolvedRecordingTarget.swift" \
  "$ROOT/CueRecord/Recording/Core/Recording/RecordingSync.swift" \
  "$ROOT/CueRecord/Recording/Core/Recording/RecordingPixelFormatPolicy.swift" \
  "$ROOT/CueRecord/Recording/Core/Recording/RecordingMetrics.swift" \
  "$ROOT/CueRecord/Recording/Core/Recording/RecordingArtifactOrganizer.swift" \
  "$ROOT/CueRecord/Recording/Captions/CaptionText.swift" \
  "$ROOT/CueRecord/Recording/Captions/CaptionVoiceActivity.swift" \
  "$ROOT/CueRecord/Recording/Captions/CaptionAudioResampler.swift" \
  "$ROOT/CueRecord/Recording/Captions/CaptionAligner.swift" \
  "$ROOT/CueRecord/Recording/Captions/CaptionCueBuilder.swift" \
  "$ROOT/CueRecord/Recording/Captions/RecordingCaptionScript.swift" \
  "$ROOT/CueRecord/Recording/Captions/CaptionEnglishDecoder.swift" \
  "$ROOT/Tests/RecordingCoreTests/CaptionTests.swift" \
  "$ROOT/CueRecord/Recording/Core/Recording/RecordingOutputValidator.swift" \
  "$ROOT/Tests/RecordingCoreTests/main.swift" \
  -o "$OUTPUT"

"$OUTPUT"
