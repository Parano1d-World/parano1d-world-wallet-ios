# Security review: Parano1d World Wallet 1.0.0 (build 76)

**Date:** 8 December 2026 · **Scope:** the source in this repository (App Store edition) and the Parano1d World alert service it can optionally use.

**What this is, and what it is not.** This is the publisher's own review, written by the team that builds the wallet. It is not an independent third-party audit, and it should not be read as one. It is published so that anyone can check the claims against the code. If you find something wrong, see `SECURITY.md`.

## What was checked

| Area | How it was checked | Result |
| --- | --- | --- |
| App behaviour | The full XCTest suite (`Scripts/test-public.sh`) | 259 tests, 0 failures |
| Wallet core and on-device node | `cargo test --locked` for `Node/` and `Native/` | Node: 58 tests, 0 failures. A dependency advisory gate (`Scripts/audit-deps.sh`) runs first and passed. The wallet core's tests run as part of every build |
| Verifier additions | Verifier tests for the sealed verification record and the asset State guard | passed |
| Live chain | A fresh sync from an empty folder, a second sync on saved data, and a peer-only balance check, all against mainnet | passed (see "What went wrong during this review") |
| Edition rules | `Scripts/check-public-edition.py`: no exchange, token market, NFT sale, in-app website browser or key export to websites | passed |
| Release bundle | `Scripts/check-release-bundle.sh`: no notes, documents or internal wording inside the app | passed |
| Published source | A scan of every published file for names, personal paths, private keys and access tokens. Publishing stops if anything is found | clean |
| Alert service | Unit tests for registration, signatures, replay, alert rules and removal, plus a live end-to-end check with a throwaway identity | passed |

## Properties the wallet is built to keep

1. **Keys stay on the device.** The master key is created on the device and kept in the Keychain, in an item that requires a device passcode and asks for Face ID, Touch ID or the passcode before use. It is never synced to iCloud, and no network request carries it.
2. **Nothing is signed from unverified data.** A payment is planned and signed only against chain data this device verified itself: every block header and the chain's proof, checked on the device. A server answer is never enough on its own.
3. **Nothing is shown as verified unless this device verified it.** Balances from an outside source are labelled as such, and Send waits for the verified balance.
4. **Faster sources are never trusted sources.** The app asks the Parano1d World nodes first because they are quick. Their answers go through the same on-device checks, and the app cross-checks them against an independent public node. Parano1d mode skips them and talks to mainnet peers only.
5. **A coin is never spent twice by this wallet.** Every unsettled payment reserves its exact coins in a ledger on the device. Reservations are released only when the device has verified that the payment's window is behind finality (18 blocks).
6. **A signed payment is not lost.** It is recorded before it is sent, and the identical signed bytes are sent again automatically until the device verifies a receipt.
7. **Speed-ups remove repeated work; they never skip a check.** A completed verification is remembered across restarts only as a sealed record: an HMAC over the exact files and result, with a key from the device Keychain that is different for every app build. If the files change, or the key is missing, the device verifies in full again.

## Optional services and what each one sees

All of these are off, or do nothing, in Offline mode. None of them receives keys.

| Service | When it is used | What it can see |
| --- | --- | --- |
| Parano1d World nodes and explorer | Fast mode (the default) | The addresses you look up, and your IP address |
| Public node, mainnet peers | Fallback, cross-check, and Parano1d mode | The same, for the requests sent to them |
| Chat relay | Private chat and the public room | Encrypted private messages it cannot read; which chat identities exchange messages, and when |
| Instant message alerts | Only if you turn them on | Your device's push address and chat identity; which identities message each other |
| Instant wallet alerts | Only if you turn them on, after a prompt that explains the difference | Your device's push address and up to 8 wallet addresses, so the service can tell that those wallets belong to one device. The alert itself carries no address or amount. Turning the setting off removes them |

Without instant wallet alerts, nothing about your wallets is sent to the alert service; alerts come only from checks the device makes itself.

## What went wrong during this review, and what was done

Problems found while preparing builds 36 to 75. Each was fixed before the build that carries it was released.

| Finding | Fix |
| --- | --- |
| A cached payment plan could have started a second full verification beside the running chain check, risking the app being closed for memory | The cached path is allowed only when the saved chain is already verified in this process |
| A saved boundary could be stale within a few blocks of a payment-epoch change | The saved boundary is refused when 8 or fewer blocks remain; the live check runs instead |
| A late-confirming payment could raise a false "left your wallet" alert | That alert is held while a payment approved on this device is pending, and for 30 minutes after a send |
| An expired token or NFT payment was retried and reported as a failed check on every launch | The node now answers "cannot be told from coins" once; the receipt check still decides |
| Receipts for wallets other than the open one stayed unverified | Every saved ledger on the device is checked |
| "Available" and Max treated the whole balance as held while one payment was pending | Available is counted coin by coin; only the coins a pending payment uses are held |
| Token and NFT reads waited for a whole chain check | The node guards the asset State database only while it is open; a read may skip the wait only when the saved chain is already verified |
| A payment that was already final could still show as pending and come off the available amount | Pending and confirming amounts are worked out in one pass from the block of the balance shown; a final payment's receipt check no longer waits out a pause |
| One live-chain check failed on a peer that sent a block different from the one it announced | The node rejected it, as designed, and the check was run again in full before release |
| Two stuck Bluetooth connection attempts could hold both connection slots, so one phone could receive but not send | An attempt that hasn't become a working link in 8 seconds is dropped and its slot freed |
| After iOS restored the app's Bluetooth service, the phone could stop advertising itself | It advertises again whenever it isn't |
| A "busy" Bluetooth answer ended the link | The same piece is resent half a second later on the same link |
| Payment requests in chat waited for the next periodic check before going to nearby phones | They are queued for nearby phones at once, like messages |
| An earlier build (45) briefly let Parano1d mode change chat and alert settings on its own | Removed. Parano1d mode changes the wallet route and pauses the public room, and blocks a mode change mid-payment |
| A printed gift card came out at about a third of its intended size | The card picture is drawn at a fixed width and height on the page |
| One line of new code did not compile on the first attempt | Fixed, and the whole test chain was run again from the start |
| Chat had a Translate button that handed a message to the phone's default translation app, which can be a third-party service | Removed. Messages are translated only on the device with Apple's translator, or not at all |
| A Bluetooth chat needed each phone to open its own connection to the other, so messages could arrive one way only | One connection now carries messages both ways; a message shows as Sent only after the other phone confirms it has it |
| A packet another phone refused once was skipped for good, and only a broken packet should be refused | A refusal lasts two minutes; the receiving phone refuses only a packet that fails its own checks |
| An offline payment could be signed from a chain check so old that its 144-block validity period had already ended, so it could never confirm | Before signing offline, the time left is estimated from the age of the last verified block; with under 10 minutes left nothing is signed |
| A payment saved offline was sent only after other checks finished, so it could stay unsent after the connection came back | Saved payments are sent first, as soon as the phone is online, using the exact bytes already approved |
| Parano1d mode still asked servers about the wallet in four places: explorer address history, transaction lookups, NFT artwork and token price history | Blocked while Parano1d mode is on; a test fails if any of those requests is allowed. Saved artwork and history still show |
| At launch, before the phone had finished unlocking, the lock screen could show a Keychain error (-25308) although nothing was wrong | The app waits for the phone to unlock and shows no error |
| After a transfer between two of the user's own wallets, the wallet list briefly counted the amount in both | The list subtracts a pending send from the sending wallet's saved balance |
| The public room offered "Report" and "Hide and block" on the user's own posts | Those actions appear only on other members' posts |
| Two lines of the new cold wallet screen did not compile on the first attempt | Fixed, and the whole test chain was run again from the start |
| Published dependencies carried known advisories (RustSec), several in networking code that talks to untrusted peers: QUIC (quinn-proto, quinn-udp) memory exhaustion and remote panics, Tokio, zstd, url, TLS root certificates, snow, crossbeam-epoch, rustix, anyhow | Updated to fixed patch releases in the wallet's own lock files (`Node/`, `Native/`) in build 62. The full test chain and the live mainnet node check were run again |
| Tokens are anyone's to create, so a token could be named to look like NOID, or hide characters in its name | Names that read like NOID or Parano1d (case, spacing, accents and look-alike characters ignored) are marked "Not NOID"; invisible and direction-changing characters are removed from shown names and the name is marked |
| Nothing stopped an accidental second payment of the same amount to the same address | Sending the same NOID amount to the same address as a payment approved in the last 10 minutes asks once first; it never blocks |
| Pending swaps in peers' pools were unreadable to the wallet, so a coin used by someone's waiting swap was not treated as taken | The wallet reads pending swaps and treats their coins as in use when planning any payment |
| A cold phone can't be updated without going online, so a later wallet build that changed the QR format could have left a cold phone unable to sign | The cold wallet QR format (version 1) is frozen. Every later build must keep reading and writing it, and a test fails the build if its bytes change. The cold phone announces which formats it reads |
| After going offline and back online, the public room could wait several seconds or need a manual refresh | The room reloads as soon as the phone is back online, and a request left waiting from before the drop no longer holds it busy |
| Sending the same amount to the same address within 10 minutes kept that recipient and amount in app settings until the next send | Entries older than 10 minutes are removed whenever the list is read |
| A token name built from joined emoji was marked as having hidden characters | A joiner between two emoji is kept; one hidden between letters is still removed and marked |
| Parano1d mode still passed strangers' encrypted Bluetooth packets on to the chat relay | The hand-off pauses in Parano1d mode |
| The cold phone didn't say when it had already signed the same payment | It shows the date it signed it before; signing again can't pay twice |
| The everyday phone could start a cold payment with under 10 minutes left in its period | It refuses and says to try after the period ends |
| A phone set as the cold signer still showed chat, prices and other online features | Cold mode: only the cold signer screen, Offline mode forced on, network features off, a constant banner, and a full-screen warning while any network or Bluetooth is on |
| If a cold phone had been online with its key, moving everything off it needed the exact balance typed in | Send everything on the everyday phone moves the whole balance minus the fee; the cold phone signs it once offline again |
| After deleting and reinstalling the app, an app code kept by iOS from the earlier install blocked setup with nowhere to enter it (tester report) | With no wallet on the phone, the leftover code is removed after the phone's own passcode or Face ID, and setup continues |
| Moving QR codes could be slow to read at arm's length or in bright light | Codes are drawn with larger modules, the screen goes to full brightness and stays awake while a code shows, and a Slower option halves the frame rate. The frame contents (format 1) are unchanged |
| The scanner showed only a line of text while reading | A viewfinder, a ring that fills as parts arrive, and a tap when the message is complete or damaged |
| The cold phone showed the recipient as one long line | The first 7 and last 5 characters stand out for comparison, with the amount large and the total leaving the wallet shown |
| Records of payments made on this phone (the duplicate-send check and the cold signer's list) were kept in app settings, which iOS keeps readable after the first unlock since the phone started | They are kept in one file under Apple's strongest file protection, readable only while the phone is unlocked and never backed up |
| A background chain check could move the verified chain forward without refreshing the open wallet's saved coins, so a payment period later the phone refused to sign offline with a technical message | The background check refreshes the open wallet too (its public address only), and the message now says plainly to go online for a moment |
| A payment written offline and carried to its recipient over Bluetooth or the relay waited for the recipient to tap Forward before it reached the network | When the recipient's phone opens it online and the network doesn't have it yet, it submits the exact signed bytes at once; the sender's phone still resends them when it is back online |
| A Bluetooth link could stay counted as connected after the other phone stopped answering, so one phone showed Connected while the other had no link (tester report) | Each link is checked after 10 seconds of silence and dropped if the other phone doesn't answer within 5 seconds, then reconnects. Packets that arrived while the wallet was locked are shown on unlock |
| Tap to pay (new): a payment handed over Bluetooth could be accepted without checking it | The receiving phone checks the signed payment pays its own address at least the amount asked before showing Received; it never adds it to the balance until it is in a block. Both screens show the same 4-digit code, and the paying phone picks only the phone held against it |
| The wallet record was protected by the device Keychain (Face ID, passcode or app PIN) only; anyone able to read that Keychain item could use the key | Optional key passphrase: the record is sealed again with ChaCha20-Poly1305 under an Argon2id key (64 MiB, 3 passes) from a passphrase that is never stored. Required on a cold signer, typed at unlock and again before every signature. The derived key is wiped when the wallet locks. Every write is sealed; the sealed copy is read back and checked before it is kept |
| New installs asked our nodes for wallet data by default, so those nodes saw the addresses looked up | Privacy levels: Private is the default for new installs (blockchain peers only for wallet data, no address or asset lookups, no external pictures). Fast is opt-in with a disclosure. Parano1d is the strictest and locked. Existing installs keep their mode |
| An offline phone whose saved data was from an earlier payment period could not sign until it went online itself | Mesh chain refresh (new): a nearby online phone, only if its owner turned helping on, carries a newer chain point and coin proofs. The offline phone appends the headers to its own finalized chain, verifies everything with the same verifier as a mainnet peer download, checks each coin proof against that chain, and installs only by atomic rename; anything wrong is discarded and the old data stays. Off in Parano1d mode |
| Tap to pay: the receiving phone retried sending a received payment for 3 hours, then dropped it without telling anyone. If the payer had already spent the same coins from another device holding the same key, the receiver never learned the payment failed | The receiving phone follows each tap payment to the end: sent, then confirmed in a block, or Not accepted. It rebroadcasts the same bytes if the network loses it. A refusal (coins already spent, invalid) or 3 hours without reaching the network marks it Not accepted and always posts a notification. The paying phone already reserves the coins in its own pending ledger, so it can't spend them twice; the remaining case is a payer spending the same key elsewhere first, which only the network can settle |
| With the key passphrase on, an unlocked everyday wallet approved payments with Face ID or the app code alone | Optional Ask before every approval: payments, revealing the key and other protected actions also need the key passphrase, checked against the sealed record. Off by default; a cold signer always asks before each signature |
| Tap to pay: a received payment that couldn't reach the network kept trying for 3 hours before the shop was told, long after the payer had left | Online, a received payment gets 1 minute to reach the network (2 if a send is still running), then it is marked Not accepted with an always-posted notice, while the payer is still there. Offline, the screen says at once not to hand over goods, and it keeps trying for 3 hours. A payment failed for time stays watched; if it lands later it becomes Confirmed with an always-posted notice to refund a second payment. A real refusal is final |
| The app explained how to use a VPN but never showed whether one was on | A live VPN on/off line on the Privacy level and VPN screens, read from the phone's own network settings and never sent anywhere |
| The Settings list said "Hides your IP address" on the VPN row whether a VPN was on or not, and Notifications didn't say that tap payment problems always alert | The VPN row shows VPN on or VPN off live. Notifications has a Tap payments section: Not accepted and Confirmed late always alert; Confirmed follows NOID received |
| In the orange looks (Parano1d), on and off states shared the theme's orange, so VPN on and VPN off looked alike | On and confirmed use the look's own colour, like Synced; off and not accepted are always red, never orange, and each has its own icon and words |
| There was no clear, public way to report a security issue, and the GitHub commits weren't signed or tied to a build | Settings > Help and legal > Report a security issue (mail with the subject Security; never asks for keys). The public repo gets a full SECURITY.md: reporting, response times, scope, how to check the source. Commits are signed with a key kept only on the publishing Mac, and each commit names its App Store build and the SHA-256 of the source manifest and pinned verifier list |
| There was no single way to delete everything the app keeps on the phone | Settings > Security > Delete data: type DELETE, approve with a fresh unlock (and the key passphrase when Ask before every approval is on). Refused while a payment may still settle. Removes this phone's addresses from the instant alert service first, then every Keychain item and setting at once; files are removed at the next launch before anything opens them. Public #parano1d posts stay, with an email route to ask for them to be hidden |
| Tap to pay and Get paid by tap were two separate screens with plain layouts | One Tap to pay screen with a Pay / Get paid switch; only one side runs at a time, so Bluetooth never scans and advertises together. Spreading rings while searching (still with Reduce Motion), a large 4-digit match code in boxes, and a Received > Sent > Confirmed (or Not accepted) tracker |
| Delete data couldn't ask for the person's public #parano1d posts to be hidden | Optional step, on by default: one request to parano1dworld.com signed by the chat identity before anything is deleted. The core signs only /v1/chat/forget/<own identity> and refuses any other. If it can't be sent, the erase still happens and the person is told to email support |
| The node's networking library (libp2p 0.55) had 21 published advisories: a hostile peer could crash or stall the phone's node (gossipsub backoff overflow, yamux frame panic, DNS resolver loops, QUIC races) | Upgraded to libp2p 0.57.1 (gossipsub 0.50.1, yamux 0.14.1, hickory 0.26.4, quinn-proto 0.11.19, rustls 0.23.48). Only the networking glue changed; consensus, verification and wallet code are untouched. 58 app node tests, 215 networking tests and 63 node tests pass, and the live mainnet node check passes before upload |
| Tap to pay: holding phones top to top started AirDrop/NameDrop, which delayed the connection, and the message flickered between states | The phones are held close together (back to back if AirDrop opens). Closeness is −60 dBm twice with an 8 dB margin, and both people still match the 4-digit code. Retries wait between attempts, so the message stays steady. Pay an amount: one Face ID approval held 60 seconds for that exact amount and the tapped phone's address only; anything else asks again |
| An outside peer review of this repository (8 Dec 2026; source review, Rust builds, tests, fuzzing and proof-of-concept checks; not a certified audit) found no critical or high issues and no drainer, backdoor or key exfiltration. It reported stale dependency pins with published advisories and no advisory check in the build, gift-card records (recipient, message, amount) kept in app settings, and one App Store link lookup that followed redirects | Dependencies updated to patched releases in every lock file (serde_json 1.0.157, url 2.5.9, crossbeam-epoch 0.9.20, quinn-udp 0.5.16, webpki-roots 1.0.10, zstd 0.13.4 with the same zstd 1.5.7 library, anyhow 1.0.103, rustix 1.1.6). `Scripts/audit-deps.sh` now fails the build on any known advisory except the two listed under Known limits. Gift-card records moved into the protected file (readable only while the phone is unlocked, never backed up); a restored phone gets its cards back with Find my cards. The App Store lookup refuses redirects like every other request. The reviewer's proofs showed the serde_json advisories are not reachable here (no RawValue or bool-keyed maps; the 128-level nesting limit holds at the 4 MB request cap) |

## Known limits

- **The cold wallet is new in build 61 and had not been tried on physical devices when this was written.** It signs only while the phone reports no network path and Bluetooth off, after the same payment review as an ordinary send. A phone's radios are switched off, not removed, so it is below a dedicated hardware wallet.
- **The Bluetooth hand-off to the internet is new in build 61** and had not been tried across three physical phones when this was written. It passes on only signed, encrypted packets exactly as received.
- **Two advisories need a major upgrade in the pinned upstream verifier.** curve25519-dalek 4.x (RUSTSEC-2026-0620) affects only its AVX-512 code, which iPhones, iPads and Apple-silicon Macs do not have. libsqlite3-sys 0.30 (RUSTSEC-2026-0459) is in the verifier's dependency tree; the app's own code opens no SQLite database. Both will be taken when the upstream verifier moves to the newer major versions. `bincode` 1.x and `paste` are flagged as unmaintained (no known vulnerability).
- **No certified audit yet.** One outside peer review has been done (see the table above). Treat this document as a description to verify, not as proof.
- **The first launch after each update verifies in full.** The sealed record is tied to the app build on purpose.
- **Background checks depend on iOS.** iOS decides when an app may run in the background and stops it when the app is swiped closed. Alerts from the device's own checks can therefore be late. Instant wallet alerts exist for people who accept the privacy difference described above.
- **Instant wallet alerts cover incoming NOID payments,** not tokens or NFTs, and they are a hint: the device still verifies everything when the app is opened.
- **Under heavy network load the wallet is conservative.** A payment whose fee would be below what the network currently accepts stops before signing, rather than risk being stuck.
- **One "final check before signing" failure and one slow chain check** were seen on an earlier build without a recorded cause. Later builds record the reason; neither has been reproduced.

## Check it yourself

```
bash Scripts/validate-public.sh      # edition rules, build, Rust tests, XCTest
shasum -a 256 -c <(python3 -c "import json;[print(v+'  '+k) for k,v in json.load(open('GITHUB-SOURCE-MANIFEST.json')).items()]")
```

`GITHUB-SOURCE-MANIFEST.json` lists the SHA-256 of every source file, and `Vendor/sources.json` pins the upstream code.
