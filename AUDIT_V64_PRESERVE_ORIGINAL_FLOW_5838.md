# V64 — Preserve Original Flow (Build 5838)

Version 1.0.64+5838; revision V64-PRESERVE-ORIGINAL-FLOW-5838. Release Candidate, not production-certified.

## Scope and baseline

Developer instruction: do not change existing business flow without the developer's knowledge/approval. The original source is `revisi_lagi.zip` (V57), not an assumed version. V63 is the reference for selective technical carry-forward. Rebase the complete original source and retain only narrowly scoped SALE technical safeguards. This is deliberately NOT a cumulative merge of every V58–V63 behavior. All 313 original files remain present; 307 are byte-identical to V57 and six differ. 37 of the previously modified original files in V63 were restored byte-for-byte. Every original screen/widget, the original receipt, payment screen, purchase/return/customer/warehouse/dashboard/report/shift screens and their module-specific services, original connectivity service, Fast Checkout flag, lockfile, SQLite schema and offline payment policy are unchanged. `completeSale` implementation is byte-identical to V57. Shared coordinator/repository changes may still affect SALE projections and shared sync timing. No claim of runtime equivalence.

Original backend `src (10).zip` copied byte-for-byte; SHA-256 `0ebf1e7cbc5f99aa55b53066be2585844e3af55c8040d5d109c9dba560ca5b1e`. No database migration, endpoint addition, server code change, data deletion, or change to original source archive. The earlier V63 backend is identical.

## Changes retained and new choices

1. `lib/services/pos_service.dart`: original default online-first remains. Preserve existing explicit opt-in `FAST_CHECKOUT_LOCAL_FIRST=true` (default false); build without this flag to preserve V57 default. For fully paid TUNAI, zero redeemed points, nonnegative paid/total, and passing the original local item/expiry and customer guards, shorten pre-write readiness and expiry checks. The existing transport-only fallback is used if no HTTP response is received; the existing transactional offline guards still run. A real HTTP rejection (including expiry/stock/auth 4xx or 5xx returned by preflight) still fails closed. The route is not changed to offline after a SALE POST. Retain V63 search generation/dispose guards without changing search matching or pricing. Clear the committed cart before creating a new empty one, so a failure creating the next cart does not expose an already-committed cart for re-submission. Existing screen, receipt and refresh path remain.
2. `lib/services/checkout_network_policy.dart` (new): ordinary cash eligibility and transport classification. Read-only network budget 3 seconds; first SALE POST budget stays 15 seconds. These are chosen starting values, not measured device latencies. DP/piutang, QRIS, transfer, point redemption, and carts that fail local eligibility keep the original network budgets/validation. Existing actual-offline routes still apply for eligible offline transactions under V57 rules.
3. `lib/services/global_sync_coordinator.dart`: only eligible ordinary cash checkout gets shorter pre-write/readiness/expiry and ambiguous post-write receipt lookup. If first POST returns an ambiguous transport error (null status/502/503/504), make one status lookup for the same UUID (3s). If unresolved, mark existing mutation retryable and use existing durable wake/recovery. No additional health+POST+status cycle on the foreground for that specific ambiguity. Other responses and other payment paths retain V57 retry behavior. The initial POST may still take 15s; online checkout must receive ACK before success/receipt. Do not silently treat an ambiguous POST as a new offline sale. Direct, batch and explicit recovery must claim SALE atomically; use original manual recovery endpoint. Newly committed online row reserves existing 20s queue hold; foreground may bypass only fresh hold. Pending hold is released after attempt if row remains pending, to permit automatic wake. Crash fallback is 20s. No new connection indicator or general circuit breaker.
4. `lib/repositories/local_global_sync_repository.dart`: SALE CREATE atomic claim matches row ID, mutation, owner, device, entity and exact stored payload; no duplicate worker claim, terminal ACK/cancel downgrade or automatic send of needs_review. Manual recovery can claim review/backoff but not active/terminal rows. Protect SALE retry and credential update from stale terminal/live status. Existing reconnect resets non-SALE sending as before; active-looking SALE only recovers after existing 2-minute stale window. Reconnect still releases retryable rows; actual abandoned sending may take longer than V57 immediate reset to avoid resetting an in-flight sender. Recovery query respects hold/backoff. Non-SALE atomic claim changes from V63 are intentionally not carried forward. No schema change.
5. `lib/repositories/local_sales_repository.dart`: add read-only customer eligibility to the optional local-first check; prevent retry from reopening acknowledged/cancelled/sending SALE. The completeSale transaction body is unchanged.
6. Build version only: `lib/app_build_info.dart`, `pubspec.yaml`.

### Explicit behavior differences requiring acceptance

- Slow connection, before first business write: ordinary eligible cash may take the existing offline provisional route after 3s instead of V57's 10s readiness/expiry timeout. A response which would have arrived between 3 and 10s may now arrive too late for this attempt. Server still validates the identical queued sale on sync; local eligibility is not server authorization. HTTP responses received with business rejection are not converted to offline success. No new payment authorization semantics.
- After SALE POST: 15s first write timeout remains; if ACK is ambiguous, do one 3s status lookup then defer further retry for eligible ordinary cash only. This can surface the existing ACK-not-confirmed message sooner than V57, rather than recovering ACK in the same foreground action. Never repeat payment or create another sale. There is no guaranteed 1–2s response after a business POST has already begun; shifts, database, scheduling and other operations may add delay. Explicit fast-checkout build flag must not be set if original online-first is desired.
- Queue protection: two SQLite senders cannot claim the same row at the same time in the tested SQL. A live-looking SALE `sending` will not be reset immediately at reconnect; interrupted rows recover using the existing stale window. SQLite claim is not proof of exactly-once server operation or multi-device correctness.
- Modules restored to V57 intentionally lose previous V59–V63 optimizations, including product warehouse preview changes, global pending stock gate, customer save changes, purchase draft/reconciliation dialog, dashboard cache-first, report totals/filter/export modifications, separate shift totals, connection indicator, and generic outbox changes. Their original issues may still exist. Purchase online idempotency is not fixed; no change to contract. Existing V57 rules/errors and existing limits are not silently replaced.

## Real tests performed

- Source comparison: 313 original / 307 identical / 6 modified / 0 deleted; 37 V63-modified originals restored. All screen/widget originals, SQLite schema, flag and lockfile exact; completeSale body exact. See `SOURCE_COMPARISON_V64.txt` and `DIFF_V57_TO_V64.patch` for full list and exact differences.
- `python tools/test_v64_sale_queue_sql.py`: 34/34 passed on actual extracted SQLite claim/reconnect/retry expressions and original sync_queue CREATE SQL. Tests include ownership/device/mutation/payload mismatch, fresh hold, due retry, manual recovery, terminal guard, reconnect of stale versus recent SALE and two concurrent SQLite connections. These do not exercise the Dart methods or MySQL business transaction end-to-end. See `SQLITE_SALE_QUEUE_V64.log`.
- PHP CLI lint 128/128 on unchanged PHP source (see `PHP_LINT_V64.log`). PHP version 8.4 in environment; not proof of PHP target version compatibility.
- 5 Dart unit test groups in `test/v64_preserve_original_flow_test.dart` provided but not run. No Flutter/Dart SDK, platform files or plugin assets in this environment. No MySQL dump/staging, no device and no printer test. No measured latency, load, packet loss or cross-device test.

## Installation without merging obsolete patches

V64 ZIP contains full original `lib`, `pubspec.yaml`, `pubspec.lock` and V64 test/tools/docs. Back up your project and DB, record pending UUIDs and use staging. For a source tree previously containing V58–V63, replace the source `lib` from V64 as a complete folder, not selectively merging changes, to avoid leaving an unused V62 report policy file. Do not delete your platform files (`android`, `windows`), `assets`, local printer package or any actual device/app database. Archive old *generated revision* test scripts (`test/v58_*`, `test/v59_*`, `test/v60_*`, `test/v61_*`, `test/v62_*`, `test/v63_*`) outside the active test directory; keep independent developer tests. Old generated tests refer to deliberately restored features. Do not delete any original developer files. If you have modified production source since supplying V57, compare this patch against your current tree first; do not overwrite those unrelated changes blindly.

```
flutter pub get
flutter analyze
flutter test test/v64_preserve_original_flow_test.dart
flutter build apk --release --dart-define=FAST_CHECKOUT_LOCAL_FIRST=false
flutter build windows --release --dart-define=FAST_CHECKOUT_LOCAL_FIRST=false
```

Backend upload not required if installed backend is byte-identical to the original. No database migration or uninstall. If V58–V63 already ran in production, their existing pending rows are not deleted by V64, but payload/status compatibility must be tested on a backup/staging copy first. The code has not been proven to reconcile every state produced by prior builds.

## Acceptance gates (Android and Windows, staging)

| Scenario | Expected result |
|---|---|
| Stable online TUNAI | Same preflight/ACK/receipt flow as V57; no forced provisional receipt; compare original totals/stock/points |
| Eligible cash, preflight HTTP timeout | Existing offline provisional receipt; one SALE and one outbox; auto sync after recovery |
| Preflight HTTP 422 or authorization rejection | Original rejection; no offline bypass |
| Network lost after first POST, server commit uncertain | Same mutation, one short status probe; no success without ACK, no second payment; background replay |
| Actual offline cash + reconnect | Same offline policy and receipt, pending automatically sent |
| QRIS/transfer/points/DP/piutang | Original eligibility/payment rules, no new shortened budget |
| Batch/expired/consignment/warehouse stock | Original server/SQLite guard; no relaxation |
| App kill after commit, before receipt | Committed sale remains; next cart cannot duplicate it; hold expires |
| Two SQLite senders + reconnect | At most one active claim; stale row recovers; no terminal downgrade |
| Two real devices same SKU | Compare server stock, ledger, and conflict outcomes; no production approval until proven |
| Purchase, returns, mutation, reports, receipt and printer | Compare to V57 with same data, role and filters; exact expected workflow |
| V58–V63 upgrade to V64 | Existing queue intact, no missing or duplicate SALE; use backup of real queue state |

Release decision: RC only. User must validate the explicit timing/transport behavior above. No hidden modification to other workflows. Future feature, UI, formulas, business logic or database/API changes should be proposed separately for approval.
