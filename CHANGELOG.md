# Changelog

All notable changes to **EmbyFlow** (iPhone & iPad Emby Client) will be documented in this file.

## [0.1.0] - Unreleased

### P0: Protocol & Main Route Audit (`v1.uhdnow.com`)
- Verified 11/11 read-only endpoints against `https://v1.uhdnow.com` (UHD Media Server 4.9.3.0 behind Cloudflare).
- Confirmed MKV / 4K HDR HEVC / EAC3 / embedded `subrip` primary format, dedicated VOD subdomain `v1-vod2.uhdnow.com` with `HTTP 206` Range support, 17 libraries (~29,920 titles), and unscaled ~1 MB poster responses.
- Added automated read-only protocol probe `tools/probe-emby.mjs`.

### P1: Long-Term Infrastructure & `EmbyCore` Verification
- Extracted injectable `HTTPTransport` protocol for deterministic offline retry & Cloudflare 520–524 unit testing.
- Added `MediaSource.requiresEnhancedPlayer` router helper for MKV / EAC3 / ASS / PGS detection.
- Added `.editorconfig`, `.swiftlint.yml`, `VERSION`, split CI (`ci.yml` fast Swift 6 core gate + `ios.yml` macOS IPA build), and `tools/check-all.mjs` local Windows pre-push quality gate.

### P2: Private Repository & First Verified Cloud macOS Build
- Created private repo `embyflow-ios`, passed `ci.yml` and `ios.yml` (`macos-15`) on first run, produced verified 887 KB `EmbyFlow-unsigned.ipa`.

### P3: `StreamCacheEngine` Extraction, Hedging, Prefetch & Live 4K Stress Verification
- Extracted pure-Swift `StreamCacheEngine` into `EmbyCore` with RFC 7233 `HTTPRangeSpec`, single round-trip block fetch (eliminated duplicate block downloads), single-flight 10x concurrency deduplication, true hedged-request recovery, 302 Origin Token Isolation with expired CDN auto re-resolution, background ahead prefetch, and LRU disk eviction.
- Refactored `LocalStreamProxy` into a thin `Network.framework` loopback adapter over `StreamCacheEngine`.
- Verified 20/20 offline Swift 6 unit/stress tests + live `v1-vod2.uhdnow.com` 11.66 GB 4K MKV benchmark (`2407ms` cold -> `1ms` cached, valid EBML header & tail Cues block).
