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
