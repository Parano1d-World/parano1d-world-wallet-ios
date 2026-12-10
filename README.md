# Parano1d World Wallet

Self-custody NOID wallet for iPhone, iPad, Apple Watch and Mac. Published by KoAjent LLC (Parano1d World). This is the source of the App Store edition.

**Website:** [parano1dworld.com](https://parano1dworld.com) · **Privacy:** [parano1dworld.com/privacy](https://parano1dworld.com/privacy) · **Security review:** [`SECURITY-REVIEW.md`](SECURITY-REVIEW.md) · **Report a vulnerability:** [`SECURITY.md`](SECURITY.md)

## What it does

- **Keys stay on your device.** They're created on the device and stored in its Keychain. That item requires a device passcode, asks for Face ID, Touch ID or the passcode to use, and is never synced to iCloud.
- **The phone verifies the chain itself.** An on-device node downloads every block header and the chain's proof and checks them on the device. Balances, tokens, NFTs and receipts are verified against that, and nothing is signed from unverified data.
- **Fast, without trusting a server.** The app asks the Parano1d World nodes first because they answer quickly, then checks what they say on the device and cross-checks it against an independent public node. Parano1d mode skips them and talks to mainnet peers only.
- **NOID, tokens and NFTs.** Send and receive NOID; view and send the tokens and NFTs you own. Several wallets and accounts, an address book, receipts, gift cards and paper wallets.
- **Private chat.** End-to-end encrypted between contacts who exchange signed invitations, plus a moderated public room.
- **Mining monitor.** Pair your own mining computer to see its status and start or stop it. The phone never mines.
- **No trading screens.** There's no exchange, token market or NFT sale in this edition. A website you link with Wallet Link can ask the wallet to approve a payment or a swap; each request gets its own review and Face ID, and swaps are off for each site until you turn them on.

## How verification works

It is a verifying node, not an archival full node. iOS only lets an app run in the background for short, occasional windows, so a phone can't stay connected, keep every block and serve other peers. Instead:

1. The device downloads the block headers and the chain's proof from the Parano1d World nodes, a public node or mainnet peers.
2. It checks consensus and the proof on the device. A source that sends something inconsistent is rejected.
3. Your balance, tokens and NFTs are checked with proofs against the headers the device just verified.
4. A payment is planned and signed only against that verified state, and its receipt is verified the same way.

A completed verification is remembered across restarts as a sealed record tied to the exact files and to the app build. Anything else is verified in full again.

## Alerts and privacy

By default, alerts come only from checks the device makes itself, and nothing about your wallets is sent to an alert service. Two settings are optional and off by default: instant message alerts, and instant wallet alerts when the app is closed. Each explains what it shares before it turns on. The details are in [`SECURITY-REVIEW.md`](SECURITY-REVIEW.md) and the privacy policy.

## Build

You need a Mac with Xcode, XcodeGen and the Rust toolchain in `rust-toolchain.toml`.

```
bash Scripts/validate-public.sh                    # edition rules, build, Rust tests, XCTest
DEVICE=ipad bash Scripts/run-public-simulator.sh   # or leave DEVICE unset for iPhone
KOAJENT_TEAM_ID=<your team> bash Scripts/build-mac.sh
```

Signed archives need your own Apple Developer team. The archive scripts never upload anything.

## Layout

| Folder | What it holds |
| --- | --- |
| `App/` | iPhone, iPad and Mac app (SwiftUI) |
| `WatchApp/`, `WatchWidgets/` | Apple Watch app and complications |
| `Native/`, `Node/` | Rust wallet core and on-device node |
| `Vendor/` | pinned upstream sources; hashes in `Vendor/sources.json` and `GITHUB-SOURCE-MANIFEST.json` |
| `Tests/` | Swift and Rust tests |
| `Docs/`, `Research/` | design notes and research models (not shipped in the app) |

## Licence and scope

This repository is published for review and audit. See `LICENSE` for what you may do with it. What this edition contains, and what it deliberately leaves out, is listed in [`PUBLIC-EDITION.md`](PUBLIC-EDITION.md).
