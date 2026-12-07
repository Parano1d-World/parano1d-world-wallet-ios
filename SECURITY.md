# Security

## Reporting a security issue
Email **support@koajent.com** with "Security" in the subject. In the app: Settings › Help and legal › Report a security issue.
Please include what you found, how to reproduce it, and which app and version. Do not open a public issue for a vulnerability.

**Never send a master key, recovery words, key passphrase or any funded wallet's details.** We will never ask for them.

We reply within 3 days and aim to fix serious issues within 14 days. With your permission, we credit reporters in the thank-you list below. We don't offer cash rewards.

## Scope
The Parano1d World apps and websites published by KoAjent LLC. Out of scope: the Parano1d network itself (report those to its developers) and third-party sites such as exchanges.

## Checking this source
- Every file is listed with its SHA-256 in `GITHUB-SOURCE-MANIFEST.json`; each commit message names the App Store build and that file's own SHA-256.
- The pinned verifier and SDK sources are listed with their SHA-256 in `Vendor/mobile-integrity.json`.
- Commits are signed by the publisher's signing key (GitHub shows them as Verified).
- App Store builds are signed and re-packaged by Apple, so they can't be rebuilt byte-for-byte by others; this source is the exact source each build was made from.
- `SECURITY-REVIEW.md` is the running developer review, one section per build. It is not an independent audit.

## Thank you
No reports yet.
