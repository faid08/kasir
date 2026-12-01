# V65 — Sale Edit Integrity (Build 5839)

Version 1.0.65+5839. Release Candidate — not certified for production.

## Baseline and scope
V64 is the installation baseline, V57 the original flow reference. V58–V63 archives are reviewed as references for selective technical carry-forward, not merged wholesale. This decision follows the developer's instruction not to change business flows without consent. The complete V64 lib and its tests are included. Source code from earlier versions intentionally rolled back in V64 is NOT all restored. Backend PHP is byte-identical to V57/V64; no endpoint, migration, or SQLite schema change. All original files are retained. No database or pending transactions are deleted.

## New SALE_EDIT patch (E01–E03)
- E01: terminal `acknowledged`/`cancelled` protected in `markPushResult`, retry and credential update. Non-ACK cannot overwrite `needs_review` through `markPushResult`. A valid later ACK can still resolve review. Manual ACK reconciliation now checks status inside the same result transaction and refuses to race an active sender; checks saved status before claiming success. Existing ACK guards and proof fields unchanged.
- E02: atomic claim before retry probe or POST, matching entity/operation, row ID, UUID, owner, device, entity UUID, original stored payload, current status, retry count, last attempt timestamp, due time and acknowledged dependency. Existing 20s receipt hold is respected; first-ever attempt still skips GET status; prior attempts still probe before POST using same UUID. Reconnect does not reset recent SALE_EDIT sending; existing 2-minute stale recovery remains. No claim of exactly-once across devices. A process crash after claim but before POST may cause a later read-only probe; a true interrupted send may wait up to the stale window. Manual review policy and payment guard unchanged.
- E03: recheck unresolved revision using target server sale ID inside the financial enqueue SQLite transaction, before reserving shift sequence. Includes unresolved orphan shadow. Existing same-mutation dedupe retained. Existing cached canonical revision marker blocks stale base revision if another edit completed in the gap. A second local edit may be rejected sooner; business validation stays as before. Server still decides cross-device conflicts.

## Prior patches retained/reintroduced
- V64 and its selected V58/V59/V63 protections remain: online-first default, ordinary cash bounded read-only readiness before POST, original offline eligibility, SALE atomic claim, terminal guard, original receipt/checkout/payment flow and POS search guards. First SALE POST timeout 15s unchanged. POS Service byte-identical to V64.
- Selected V60 safety fixes: purchase search generation (including scan guard), return customer/supplier/expired save button lock before shift check, generation guards on return lists/detail/expired/debt, stop detail spinner after errors, dropdown does not select missing entry. Customer return aborts when source has changed during shift confirmation. Existing query/endpoint, timeout, calculation, methods, layout, mutation UUID and return workflow remain. These affect UI behavior in error/overlap conditions, not normal flow. They require device tests.
- Selected V61 customer cache revision check: a known positive older revision cannot replace a newer cached customer. No global pending-stock gate or change to transfer/opname validation.
- Selected V62 dashboard session/request guard: ignore stale response after account/token changes or clear; cache writes use captured owner key. Existing server-first request, fallback conditions, formulas, presentation and timeouts retained.
- V63 general non-SALE queue refactor is NOT merged wholesale. Extend terminal/claim protection only to SALE_EDIT (in addition to V64 SALE).

## Deliberately NOT restored (needs separate approval or testing)
- Default Local-First on good connection, new unstable indicator/circuit breaker, receipt local-only settings, warehouse preview-only/nonblocking behavior and broad stock cache hold.
- Customer save without waiting for sync, shorter timeouts across unrelated modules, purchase draft route lock and manual reconciliation dialogs, general non-SALE atomic dispatcher, changes to stock transfer/opname path, add-stock retry semantics, altered dashboard cache-first and report table/summary loading, offline filter/exports, separate shift totals. Old risks in those paths may still exist.
- E04 payment ACK evidence fallback, E05 edit open optimization, E06 final receipt refresh, E07 physical cash timing, E08 server schema validation are NOT fixed by V65. No MySQL dump supplied. Full Replace backend, sales/shift/laba/modal/point/receivable calculations, edit layout/receipt, and payment confirmation unchanged. Do not deploy changes to these contracts without approval.

## Tests actually executed
- `python tools/test_v65_sale_edit_sql.py`: 46/46 SQLite scenarios passed with exact extracted claim, duplicate, recovery and retry SQL and original table definitions. Includes two competing SQLite connections for claim and enqueue. The script also verifies static wiring of terminal guard, manual ACK, probe ordering and shift reservation ordering; these are not Flutter runtime tests. See SQLITE_EDIT_QUEUE_V65.log.
- `python tools/test_v64_sale_queue_sql.py`: 34/34 regression passed (SQL only).
- PHP 8.4 syntax lint: 128/128 unchanged files passed. This does not certify target PHP version.
- Comparison: 11 original V64 files modified (10 Dart including version file, 1 pubspec), 310/321 byte-identical before adding new docs/logs, zero removed. Against V57: 300/313 byte-identical, 13 modified, zero removed. SQLite schema, lockfile, POS Service vs V64, original Edit screen, ACK guards and receipt screen checked byte-identical. Exact diff included for changed V64 source.
- Flutter SDK and Dart absent; no Flutter analyze, Dart unit tests, Android/Windows build, MySQL transaction, printer, real concurrent cashiers or simulated network integration run. No measured response time. V65 is not ready to be declared production-safe.

## Install
Back up local database and original project. Replace the lib directory from this full source and update pubspec.yaml; keep original platform/assets/local printer package and configuration. Do not overlay obsolete V58–V63 files or uninstall the app; preserve pending transactions. Backend unchanged; no upload needed if V57/V64 already installed. Keep old V64 tests. The historical V64 audit and diff remain for reference only.

```powershell
flutter pub get
flutter analyze
flutter test test/v64_preserve_original_flow_test.dart
flutter build apk --release --dart-define=FAST_CHECKOUT_LOCAL_FIRST=false
flutter build windows --release --dart-define=FAST_CHECKOUT_LOCAL_FIRST=false
```

Required acceptance tests: online/offline sale, slow network, same sale edit on two devices, repeated save, timeout after MySQL commit, app killed before/after queue claim, retry same UUID, original payment/stock/point/receivable/laba/receipt semantics, barcode purchase, customer and supplier return under slow network, dashboard account switching. Do not delete pending entries. If build or runtime fails, send exact error and logs before production rollout.

## Changed files vs V64
- `lib/app_build_info.dart`
- `lib/repositories/local_financial_repository.dart`
- `lib/repositories/local_global_sync_repository.dart`
- `lib/repositories/local_support_repository.dart`
- `lib/screens/kulakan/kulakan_form_screen.dart`
- `lib/screens/retur_customer/retur_customer_form_screen.dart`
- `lib/screens/retur_supplier/retur_supplier_form_screen.dart`
- `lib/services/dashboard_service.dart`
- `lib/services/global_sync_coordinator.dart`
- `lib/services/sale_edit_service.dart`
- `pubspec.yaml`
