import 'dart:io' show Platform;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class LocalDatabase {
  static const databaseName = 'aplikasi_kasir_hsoleh.db';
  static const schemaVersion = 47;

  final DatabaseFactory _factory;
  final String? _databasePath;
  Database? _database;

  LocalDatabase({DatabaseFactory? factory, String? databasePath})
      : _factory = factory ?? _defaultDatabaseFactory(),
        _databasePath = databasePath;

  /// Platform adapter only. Android tetap memakai sqflite bawaan dan lokasi
  /// database lama; Windows memakai SQLite FFI tanpa mengubah schema/rule.
  static DatabaseFactory _defaultDatabaseFactory() {
    if (Platform.isWindows) {
      sqfliteFfiInit();
      return databaseFactoryFfi;
    }
    return databaseFactory;
  }

  /// Factory canonical untuk utilitas yang perlu membuka salinan SQLite di
  /// luar instance LocalDatabase (contoh: emergency export).
  static DatabaseFactory get platformDatabaseFactory => _defaultDatabaseFactory();

  static Future<String> defaultDatabaseDirectoryPath() async {
    if (Platform.isWindows) {
      final support = await getApplicationSupportDirectory();
      return support.path;
    }
    // NON-REGRESSION: Android tetap ke direktori sqflite yang sama seperti
    // semua build V57 sebelumnya.
    return getDatabasesPath();
  }

  static Future<String> defaultDatabasePath() async {
    return p.join(await defaultDatabaseDirectoryPath(), databaseName);
  }

  Future<String> _resolvedDatabasePath() async {
    final override = _databasePath;
    if (override != null && override.isNotEmpty) return override;
    return defaultDatabasePath();
  }

  Future<Database> get database async {
    final current = _database;
    if (current != null && current.isOpen) {
      return current;
    }

    final path = await _resolvedDatabasePath();
    _database = await _factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
          // journal_mode returns the resulting mode as a row, so on Android
          // it must go through rawQuery -- db.execute() rejects any SQL
          // that returns data ("Queries can be performed using
          // SQLiteDatabase query or rawQuery methods only").
          await db.rawQuery('PRAGMA journal_mode = WAL');
          await db.execute('PRAGMA synchronous = NORMAL');
        },
        onCreate: (db, version) async {
          await _createSchema(db, version);
          await _ensureStabilitySchema(db);
        },
        onUpgrade: _upgradeSchema,
        onOpen: (db) async {
          await _addColumnIfMissing(db, 'local_purchases', 'diskon_nota_1', 'INTEGER NOT NULL DEFAULT 0');
          await _addColumnIfMissing(db, 'local_purchases', 'diskon_nota_2', 'INTEGER NOT NULL DEFAULT 0');
          await _addColumnIfMissing(db, 'local_purchases', 'ppn_nominal', 'INTEGER NOT NULL DEFAULT 0');
          await _verifyCriticalSchema(db);
          // Index-only enhancement works on already-installed schema V46
          // without changing user_version or preventing safe app rollback.
          await _ensureSyncLookupIndexes(db);
        },
      ),
    );
    return _database!;
  }

  Future<Map<String, Object?>> productionQuickCheck() async {
    final db = await database;
    final rows = await db.rawQuery('PRAGMA quick_check');
    final result = rows.isEmpty ? 'unknown' : rows.map((row) => row.values.join(',')).join('; ');
    final now = DateTime.now().toIso8601String();
    await db.insert(
      'local_production_health',
      {
        'singleton_id': 1,
        'last_quick_check_at': now,
        'last_quick_check_result': result,
        'last_cleanup_at': null,
        'last_cleanup_json': null,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.update(
      'local_production_health',
      {'last_quick_check_at': now, 'last_quick_check_result': result},
      where: 'singleton_id=1',
    );
    return {'ok': result.toLowerCase() == 'ok', 'result': result, 'checked_at': now};
  }

  Future<Map<String, int>> safeProductionCleanup({Duration reportRetention = const Duration(days: 30), Duration auditRetention = const Duration(days: 90)}) async {
    final db = await database;
    final reportCutoff = DateTime.now().subtract(reportRetention).toIso8601String();
    final auditCutoff = DateTime.now().subtract(auditRetention).toIso8601String();
    final now = DateTime.now().toIso8601String();
    final result = <String, int>{};
    await db.transaction((txn) async {
      result['report_cache'] = await txn.delete('report_cache', where: 'updated_at < ?', whereArgs: [reportCutoff]);
      result['resolved_master_conflicts'] = await txn.delete(
        'local_master_conflicts',
        where: 'resolved_at IS NOT NULL AND resolved_at < ?',
        whereArgs: [auditCutoff],
      );
      result['acknowledged_media_queue'] = await txn.delete(
        'sync_media_queue',
        where: "status='acknowledged' AND server_ack_at IS NOT NULL AND server_ack_at < ?",
        whereArgs: [reportCutoff],
      );
      result['confirmed_stock_receipts'] = await txn.delete(
        'local_confirmed_stock_mutations',
        where: "status='APPLIED' AND applied_at IS NOT NULL AND applied_at < ?",
        whereArgs: [auditCutoff],
      );
      await txn.insert(
        'local_production_health',
        {
          'singleton_id': 1,
          'last_quick_check_at': null,
          'last_quick_check_result': null,
          'last_cleanup_at': now,
          'last_cleanup_json': result.toString(),
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await txn.update(
        'local_production_health',
        {'last_cleanup_at': now, 'last_cleanup_json': result.toString()},
        where: 'singleton_id=1',
      );
    });
    await db.rawQuery('PRAGMA optimize');
    return result;
  }

  Future<Map<String, Object?>?> productionHealthSnapshot() async {
    final db = await database;
    final rows = await db.query('local_production_health', where: 'singleton_id=1', limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  /// Read-only runtime QA snapshot. Never exposes mutation payloads, tokens, or
  /// customer data; it only reports queue/Shift health counters for diagnosis.
  Future<Map<String, Object?>> runtimeQaSnapshot({int? userId}) async {
    final db = await database;
    final scopedUser = userId != null && userId > 0 ? userId : null;
    final whereUser = scopedUser == null ? '' : ' AND owner_user_id = ?';
    final args = scopedUser == null ? <Object?>[] : <Object?>[scopedUser];

    Future<int> countQueue(String predicate, [List<Object?> extra = const <Object?>[]]) async {
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM sync_queue WHERE $predicate$whereUser',
        <Object?>[...extra, ...args],
      );
      return Sqflite.firstIntValue(rows) ?? 0;
    }

    final oldestRows = await db.rawQuery(
      "SELECT MIN(created_at) AS oldest FROM sync_queue WHERE status IN ('pending','sending','failed_retryable','needs_review')$whereUser",
      args,
    );
    final dependencyRows = await db.rawQuery(
      "SELECT COUNT(*) AS c FROM sync_queue child LEFT JOIN sync_queue parent ON parent.mutation_id = child.depends_on_mutation_id "
      "WHERE child.depends_on_mutation_id IS NOT NULL AND child.status IN ('pending','failed_retryable') "
      "AND (parent.mutation_id IS NULL OR parent.status <> 'acknowledged')"
      "${scopedUser == null ? '' : ' AND child.owner_user_id = ?'}",
      scopedUser == null ? const <Object?>[] : <Object?>[scopedUser],
    );
    final activeShiftRows = scopedUser == null
        ? <Map<String, Object?>>[]
        : await db.rawQuery(
            "SELECT local_uuid, idshift, kode_shift, status_shift, sync_status, open_mutation_id, close_mutation_id, waktu_buka, waktu_tutup "
            "FROM local_shifts WHERE iduser = ? AND status_shift IN ('OPEN','BUKA','CLOSING') ORDER BY waktu_buka DESC LIMIT 3",
            [scopedUser],
          );
    final saleRows = scopedUser == null
        ? <Map<String, Object?>>[]
        : await db.rawQuery(
            "SELECT COUNT(*) AS c FROM local_sales WHERE iduser = ? AND sync_status NOT IN ('synced','acknowledged')",
            [scopedUser],
          );

    return <String, Object?>{
      'scope_user_id': scopedUser,
      'queue': <String, Object?>{
        'pending': await countQueue("status='pending'"),
        'sending': await countQueue("status='sending'"),
        'failed_retryable': await countQueue("status='failed_retryable'"),
        'needs_review': await countQueue("status='needs_review'"),
        'acknowledged': await countQueue("status='acknowledged'"),
        'legacy_lowercase_sale': await countQueue("entity_type='sale'"),
        'stale_sending_over_5m': await countQueue("status='sending' AND datetime(updated_at) < datetime('now','-5 minutes')"),
        'blocked_dependencies': Sqflite.firstIntValue(dependencyRows) ?? 0,
        'oldest_unresolved_at': oldestRows.isEmpty ? null : oldestRows.first['oldest'],
      },
      'active_shifts': activeShiftRows,
      'unsynced_local_sales': saleRows.isEmpty ? 0 : (Sqflite.firstIntValue(saleRows) ?? 0),
    };
  }

  Future<Map<String, Object?>> schemaReadiness() async {
    final db = await database;
    final issues = await _criticalSchemaIssues(db);
    final marker = await db.query(
      'local_schema_migrations',
      columns: ['release_key', 'schema_version', 'applied_at'],
      where: 'release_key = ?',
      whereArgs: ['v57-stability-r5-local'],
      limit: 1,
    );
    return {
      'ok': issues.isEmpty && marker.isNotEmpty,
      'schema_version': schemaVersion,
      'release_marker': marker.isEmpty ? null : marker.first,
      'issues': issues,
    };
  }

  Future<void> close() async {
    final db = _database;
    _database = null;
    if (db != null && db.isOpen) {
      await db.close();
    }
  }

  Future<void> deleteLocalDatabase() async {
    await close();
    final path = await _resolvedDatabasePath();
    await _factory.deleteDatabase(path);
  }

  static Future<bool> _tableExists(Database db, String table) async {
    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      [table],
    );
    return rows.isNotEmpty;
  }

  static Future<Set<String>> _columnNames(Database db, String table) async {
    if (!await _tableExists(db, table)) return <String>{};
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    return rows.map((row) => '${row['name']}').toSet();
  }

  static Future<void> _addColumnIfMissing(
    Database db,
    String table,
    String column,
    String definition,
  ) async {
    final columns = await _columnNames(db, table);
    if (!columns.contains(column)) {
      await db.execute('ALTER TABLE $table ADD COLUMN $column $definition');
    }
  }

  static Future<void> _ensureSyncLookupIndexes(Database db) async {
    // Idempotent/additive. The 17k+ product-unit catalog is accessed by UUID
    // and case-insensitive barcode throughout pull/deferred replay. Preserve
    // both the schema version and the existing UNIQUE barcode constraint.
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_products_unit_uuid_lookup ON local_products(product_unit_uuid)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_products_barcode_ci_lookup ON local_products(barcode COLLATE NOCASE)');
  }

  static Future<void> _ensureStabilitySchema(Database db) async {
    // Only additive/idempotent repairs are allowed here. Existing transaction,
    // stock, financial, and outbox data must never be rebuilt or discarded.
    await _addColumnIfMissing(db, 'sync_queue', 'depends_on_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'sync_queue', 'server_ack_at', 'TEXT');
    await _addColumnIfMissing(db, 'sync_queue', 'server_result_json', 'TEXT');

    // V57-5767 Nota: snapshot isi kemasan hanya metadata tampilan nota.
    // Additive-only; tidak mengubah qty, konversi stok, harga, atau outbox lama.
    await _addColumnIfMissing(db, 'local_sale_items', 'isi_konversi_snapshot', 'INTEGER');
    await _addColumnIfMissing(db, 'local_sale_items', 'nama_satuan_isi_snapshot', 'TEXT');

    // V57-5808 Harga bertingkat ECER. Tabel baru dipisahkan dari grosir
    // supaya data tbharga_grosir/local_wholesale existing tetap utuh dan
    // kedua kategori boleh memiliki minimal qty yang sama.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_retail_prices (
        idharga_ecer INTEGER PRIMARY KEY,
        idproduk_satuan INTEGER NOT NULL,
        minimal_qty REAL NOT NULL,
        maksimal_qty REAL,
        harga_satuan INTEGER NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        updated_at TEXT,
        FOREIGN KEY (idproduk_satuan) REFERENCES local_products(idproduk_satuan) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_retail_lookup ON local_retail_prices(idproduk_satuan, minimal_qty, maksimal_qty, status_aktif)');

    // V57-5810 Stok Gudang/Toko. Stok existing di local_products tetap
    // berarti STOK TOKO supaya upgrade tidak memindahkan/mereset stok lama.
    // Gudang adalah saldo terpisah yang mulai dari 0 dan diisi oleh Pembelian
    // baru. Transfer Gudang -> Toko dicatat sebagai mutasi audit terpisah.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_warehouse_stock (
        idproduk INTEGER NOT NULL,
        idvarian INTEGER NOT NULL DEFAULT 0,
        product_uuid TEXT,
        qty_base REAL NOT NULL DEFAULT 0,
        server_synced_at TEXT,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (idproduk, idvarian)
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_warehouse_stock_uuid ON local_warehouse_stock(product_uuid, idvarian)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_stock_transfers (
        transfer_uuid TEXT PRIMARY KEY,
        client_mutation_id TEXT NOT NULL UNIQUE,
        idproduk INTEGER NOT NULL,
        idvarian INTEGER NOT NULL DEFAULT 0,
        product_uuid TEXT,
        idproduk_satuan INTEGER,
        idsatuan INTEGER,
        nama_satuan_snapshot TEXT,
        qty_satuan REAL,
        konversi_saat_itu REAL,
        qty_base REAL NOT NULL,
        warehouse_before REAL NOT NULL,
        warehouse_after REAL NOT NULL,
        store_before REAL NOT NULL,
        store_after REAL NOT NULL,
        warehouse_unit_before REAL,
        warehouse_unit_after REAL,
        store_unit_before REAL,
        store_unit_after REAL,
        owner_user_id INTEGER,
        status TEXT NOT NULL DEFAULT 'SYNCED',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_stock_transfers_product ON local_stock_transfers(idproduk, created_at DESC)');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'idproduk_satuan', 'INTEGER');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'idsatuan', 'INTEGER');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'nama_satuan_snapshot', 'TEXT');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'qty_satuan', 'REAL');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'konversi_saat_itu', 'REAL');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'warehouse_unit_before', 'REAL');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'warehouse_unit_after', 'REAL');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'store_unit_before', 'REAL');
    await _addColumnIfMissing(db, 'local_stock_transfers', 'store_unit_after', 'REAL');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_stock_adjustments (
        adjustment_uuid TEXT PRIMARY KEY,
        client_mutation_id TEXT NOT NULL UNIQUE,
        idproduk INTEGER NOT NULL,
        idvarian INTEGER NOT NULL DEFAULT 0,
        product_uuid TEXT,
        idproduk_satuan INTEGER NOT NULL,
        idsatuan INTEGER NOT NULL,
        nama_satuan TEXT NOT NULL,
        mode TEXT NOT NULL,
        qty_satuan REAL NOT NULL,
        konversi REAL NOT NULL,
        delta_base REAL NOT NULL,
        warehouse_before REAL NOT NULL,
        warehouse_after REAL NOT NULL,
        store_current REAL NOT NULL,
        keterangan TEXT NOT NULL,
        owner_user_id INTEGER,
        status TEXT NOT NULL DEFAULT 'LOCAL_PENDING',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_stock_adjustments_product ON local_stock_adjustments(idproduk, created_at DESC)');

    // OFFLINE-02 Saldo Toko: ledger lokal additive-only. Snapshot server tetap
    // authoritative; row di tabel ini hanya menjadi overlay sampai ACK server.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_saldo_ledger (
        local_id INTEGER PRIMARY KEY AUTOINCREMENT,
        ledger_uuid TEXT NOT NULL UNIQUE,
        mutation_id TEXT NOT NULL,
        owner_user_id INTEGER NOT NULL,
        occurred_at TEXT NOT NULL,
        jenis TEXT NOT NULL,
        arah TEXT NOT NULL,
        nominal INTEGER NOT NULL,
        metode TEXT NOT NULL,
        metode_tujuan TEXT,
        keterangan TEXT,
        saldo_metode_sebelum INTEGER NOT NULL,
        saldo_metode_setelah INTEGER NOT NULL,
        saldo_tujuan_sebelum INTEGER,
        saldo_tujuan_setelah INTEGER,
        saldo_total_sebelum INTEGER NOT NULL,
        saldo_total_setelah INTEGER NOT NULL,
        local_status TEXT NOT NULL DEFAULT 'LOCAL_PENDING',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_saldo_owner_status ON local_saldo_ledger(owner_user_id, local_status, occurred_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_saldo_mutation ON local_saldo_ledger(mutation_id)');

    // OFFLINE-03 Pegawai/Petugas: hanya cache profil non-sensitif. Password,
    // PIN, hash, token, dan credential lain dilarang berada di tabel ini.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_employees (
        employee_uuid TEXT NOT NULL UNIQUE,
        iduser INTEGER PRIMARY KEY,
        username TEXT NOT NULL,
        nama_lengkap TEXT NOT NULL,
        jabatan TEXT NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        last_login_at TEXT,
        created_at TEXT NOT NULL,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_employees_search ON local_employees(nama_lengkap, username, status_aktif)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_employees_sync ON local_employees(sync_status, updated_at)');

    // OFFLINE-04 Poin & Hadiah: cache katalog hadiah + ledger/riwayat poin
    // lokal. Foto hanya direferensikan sebagai path server; bytes foto tidak
    // pernah disimpan di outbox JSON.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_rewards (
        local_id INTEGER PRIMARY KEY,
        reward_uuid TEXT NOT NULL UNIQUE,
        server_idhadiah INTEGER UNIQUE,
        nama_hadiah TEXT NOT NULL,
        kategori TEXT NOT NULL,
        poin INTEGER NOT NULL,
        foto_hadiah TEXT,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        urutan INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_rewards_status ON local_rewards(status_aktif, kategori, urutan)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_rewards_sync ON local_rewards(sync_status, updated_at)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_point_history (
        local_id INTEGER PRIMARY KEY AUTOINCREMENT,
        history_uuid TEXT NOT NULL UNIQUE,
        server_idpoin INTEGER UNIQUE,
        idcustomer INTEGER NOT NULL,
        poin INTEGER NOT NULL,
        keterangan TEXT,
        idpenjualan INTEGER,
        reward_uuid TEXT,
        server_idhadiah INTEGER,
        mutation_id TEXT,
        source TEXT NOT NULL DEFAULT 'SERVER',
        local_status TEXT NOT NULL DEFAULT 'SYNCED',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_point_customer ON local_point_history(idcustomer, created_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_point_mutation ON local_point_history(mutation_id, local_status)');

    // OFFLINE-08 Void/Retur transaksi murni lokal: durable projection retur
    // yang sumber SALE/PURCHASE-nya belum mempunyai ID server. Additive-only.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_transaction_returns (
        return_uuid TEXT PRIMARY KEY,
        mutation_id TEXT NOT NULL UNIQUE,
        owner_user_id INTEGER NOT NULL,
        source_type TEXT NOT NULL,
        source_entity_uuid TEXT NOT NULL,
        source_server_id INTEGER,
        method TEXT NOT NULL,
        refund_reference TEXT,
        note TEXT,
        total_value INTEGER NOT NULL DEFAULT 0,
        local_status TEXT NOT NULL DEFAULT 'LOCAL_PENDING',
        server_result_json TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_transaction_returns_source ON local_transaction_returns(source_type, source_entity_uuid, local_status)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_transaction_returns_mutation ON local_transaction_returns(mutation_id, local_status)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_transaction_return_items (
        local_id INTEGER PRIMARY KEY AUTOINCREMENT,
        return_uuid TEXT NOT NULL,
        source_item_key TEXT NOT NULL,
        idproduk INTEGER NOT NULL,
        idvarian INTEGER,
        idsatuan INTEGER NOT NULL,
        qty REAL NOT NULL,
        konversi INTEGER NOT NULL,
        unit_price INTEGER NOT NULL DEFAULT 0,
        value INTEGER NOT NULL DEFAULT 0,
        condition TEXT,
        reason TEXT,
        note TEXT,
        stock_delta_base REAL NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        FOREIGN KEY (return_uuid) REFERENCES local_transaction_returns(return_uuid) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_transaction_return_items_source ON local_transaction_return_items(return_uuid, source_item_key)');

    // OFFLINE-05 Absensi Admin: cache staf aktif dan projection absensi per
    // tanggal. local_attendance_events tetap durable event ledger/outbox.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_attendance_staff (
        iduser INTEGER PRIMARY KEY,
        nama_lengkap TEXT NOT NULL,
        jabatan TEXT NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        last_server_seen_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_attendance_staff_active ON local_attendance_staff(status_aktif, nama_lengkap)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_attendance_days (
        iduser INTEGER NOT NULL,
        tanggal TEXT NOT NULL,
        idabsensi INTEGER,
        jam_masuk TEXT,
        jam_pulang TEXT,
        durasi_menit INTEGER,
        status TEXT,
        keterangan TEXT,
        dicatat_oleh_nama TEXT,
        local_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        server_synced_at TEXT,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (iduser, tanggal)
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_attendance_days_date ON local_attendance_days(tanggal, status)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_attendance_days_sync ON local_attendance_days(local_status, updated_at)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_attendance_meta (
        singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
        last_server_now TEXT,
        device_seen_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_consignment_settings (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        prioritas_sumber TEXT NOT NULL DEFAULT 'MILIK_TOKO_DULU',
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        server_synced_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.insert('local_consignment_settings', {
      'id': 1, 'prioritas_sumber': 'MILIK_TOKO_DULU', 'updated_at': DateTime.now().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);

    await _addColumnIfMissing(db, 'local_shifts', 'nama_kasir_cache', 'TEXT');
    await _addColumnIfMissing(db, 'local_shifts', 'opening_device_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_shifts', 'next_sequence', 'INTEGER NOT NULL DEFAULT 1');
    await _addColumnIfMissing(db, 'local_shifts', 'open_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'local_shifts', 'close_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'local_shifts', 'admin_force_close_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'local_shifts', 'sync_revision', 'INTEGER NOT NULL DEFAULT 1');
    await _addColumnIfMissing(db, 'local_consignment_settings', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(db, 'local_consignment_settings', 'sync_status', "TEXT NOT NULL DEFAULT 'SYNCED'");
    await _addColumnIfMissing(db, 'local_consignment_settings', 'source_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'local_consignment_settings', 'server_synced_at', 'TEXT');
    await _addColumnIfMissing(db, 'local_sales', 'shift_sequence', 'INTEGER');
    await _addColumnIfMissing(db, 'local_sales', 'app_version', 'TEXT');
    await _addColumnIfMissing(db, 'local_sales', 'qris_minimum_amount', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(db, 'local_sales', 'local_visible_id', 'INTEGER');
    await db.rawUpdate('UPDATE local_sales SET local_visible_id = -ABS(rowid) WHERE local_visible_id IS NULL OR local_visible_id >= 0');
    await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS uq_local_sales_visible_id ON local_sales(local_visible_id)');

    await _addColumnIfMissing(db, 'local_products', 'server_idproduk', 'INTEGER');
    await _addColumnIfMissing(db, 'local_products', 'server_idproduk_satuan', 'INTEGER');
    await _addColumnIfMissing(db, 'local_products', 'product_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'product_unit_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'master_sync_status', "TEXT NOT NULL DEFAULT 'SYNCED'");
    await _addColumnIfMissing(db, 'local_products', 'bentuk_sediaan', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'keterangan', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'harga_dasar', 'INTEGER');
    await _addColumnIfMissing(db, 'local_products', 'conversion_source', "TEXT NOT NULL DEFAULT 'DEFAULT'");
    // Upgrade v33 -> v34: mutation PRODUCT CREATE / PRODUCT_UNIT CREATE|UPDATE
    // yang sudah COMMIT sebelum field provenance ada selalu membawa konversi
    // eksplisit per produk. Tandai hanya chain itu sebagai PRODUCT; jangan
    // menebak row SYNCED atau PRODUCT metadata UPDATE yang mungkin memakai
    // fallback kategori.
    await db.rawUpdate('''
      UPDATE local_products
      SET conversion_source='PRODUCT'
      WHERE COALESCE(conversion_source,'DEFAULT')='DEFAULT'
        AND (
          EXISTS (
            SELECT 1 FROM sync_queue q
            WHERE q.entity_type='PRODUCT'
              AND q.operation='CREATE'
              AND q.entity_uuid=local_products.product_uuid
              AND q.status<>'acknowledged'
          )
          OR EXISTS (
            SELECT 1 FROM sync_queue q
            WHERE q.entity_type='PRODUCT_UNIT'
              AND q.operation IN ('CREATE','UPDATE')
              AND q.entity_uuid=local_products.product_unit_uuid
              AND q.status<>'acknowledged'
          )
        )
    ''');
    await db.rawUpdate('UPDATE local_products SET harga_dasar=harga_beli WHERE harga_dasar IS NULL');
    await _addColumnIfMissing(db, 'local_promos', 'server_idproduk_satuan', 'INTEGER');
    await _addColumnIfMissing(db, 'local_customers', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(db, 'local_customers', 'source_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'local_customers', 'point_balance_cached', 'INTEGER NOT NULL DEFAULT 0');

    await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_queue_dependency ON sync_queue(depends_on_mutation_id, status)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_shifts_server ON local_shifts(idshift, sync_status)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_products_uuid ON local_products(product_uuid, product_unit_uuid)');
    await _ensureSyncLookupIndexes(db);

    // Barang Stability Task 2: server change yang belum boleh menimpa
    // LOCAL_PENDING disimpan durable di sini. Cursor tetap boleh maju tanpa
    // membuang event perubahan dari perangkat lain.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_deferred_master_changes (
        stream_key TEXT NOT NULL,
        server_change_id INTEGER NOT NULL,
        entity_type TEXT NOT NULL,
        entity_uuid TEXT NOT NULL,
        revision INTEGER NOT NULL DEFAULT 0,
        payload_json TEXT NOT NULL,
        received_at TEXT NOT NULL,
        last_attempt_at TEXT,
        PRIMARY KEY (stream_key, server_change_id)
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_deferred_master_entity ON sync_deferred_master_changes(entity_type, entity_uuid, server_change_id)');

    // Barang Stability Task 5: durable receipt untuk endpoint Tambah Stok
    // yang masih online-only. PREPARED bertahan bila HTTP response hilang;
    // APPLIED membuat retry idempotent juga pada projection SQLite sehingga
    // delta lokal tidak mungkin diterapkan dua kali untuk mutation yang sama.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_confirmed_stock_mutations (
        client_mutation_id TEXT PRIMARY KEY,
        idproduk INTEGER NOT NULL,
        idvarian INTEGER,
        qty_delta_base REAL NOT NULL,
        status TEXT NOT NULL DEFAULT 'PREPARED',
        created_at TEXT NOT NULL,
        applied_at TEXT
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_confirmed_stock_product ON local_confirmed_stock_mutations(idproduk, status, created_at)');

    // Task 11Q-4: projection batch stok MILIK TOKO. Batch offline harus
    // bertahan bersama optimistic STOCK_ADJUSTMENT/ADD tanpa memakai tabel
    // konsinyasi, karena ownership dan lifecycle keduanya berbeda.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_owned_stock_batches (
        batch_uuid TEXT PRIMARY KEY,
        server_idbatch INTEGER,
        product_uuid TEXT NOT NULL,
        product_unit_uuid TEXT NOT NULL,
        idproduk INTEGER NOT NULL,
        idproduk_satuan INTEGER NOT NULL,
        idvarian INTEGER,
        nomor_batch TEXT NOT NULL,
        tanggal_masuk TEXT NOT NULL,
        tanggal_expired TEXT,
        qty_awal_base REAL NOT NULL,
        qty_sisa_base REAL NOT NULL,
        harga_beli_dasar INTEGER NOT NULL DEFAULT 0,
        status_batch TEXT NOT NULL DEFAULT 'AKTIF',
        keterangan TEXT,
        server_revision INTEGER NOT NULL DEFAULT 0,
        source_mutation_id TEXT,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_owned_batch_product ON local_owned_stock_batches(product_uuid, idvarian, status_batch, qty_sisa_base)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_owned_batch_number ON local_owned_stock_batches(product_uuid, nomor_batch COLLATE NOCASE)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_owned_batch_mutation ON local_owned_stock_batches(source_mutation_id, sync_status)');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_master_category_conversions (
        local_id INTEGER PRIMARY KEY,
        server_id INTEGER,
        conversion_uuid TEXT NOT NULL UNIQUE,
        local_category_id INTEGER NOT NULL,
        local_unit_id INTEGER NOT NULL,
        category_uuid TEXT NOT NULL,
        unit_uuid TEXT NOT NULL,
        konversi INTEGER NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_category_conversion_pair ON local_master_category_conversions(local_category_id, local_unit_id, status_aktif)');
    await db.execute("CREATE UNIQUE INDEX IF NOT EXISTS uq_local_category_conversion_active_pair ON local_master_category_conversions(local_category_id, local_unit_id) WHERE status_aktif=1");
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_category_conversion_sync ON local_master_category_conversions(sync_status, updated_at)');

    // Kulakan Offline Task K2: projection transaksi pembelian lokal yang
    // durable. Tabel ini additive-only dan tidak mengganti cache/API Kulakan
    // online. Header+item+outbox dapat di-COMMIT dalam satu transaksi SQLite.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_purchases (
        local_id INTEGER PRIMARY KEY,
        purchase_uuid TEXT NOT NULL UNIQUE,
        server_idkulakan INTEGER UNIQUE,
        owner_user_id INTEGER NOT NULL,
        kode_transaksi TEXT NOT NULL,
        nomor_nota_supplier TEXT NOT NULL,
        idsupplier INTEGER,
        supplier_uuid TEXT,
        nama_supplier TEXT,
        tanggal_transaksi TEXT NOT NULL,
        tanggal_jatuh_tempo TEXT,
        status_transaksi TEXT NOT NULL DEFAULT 'PENDING',
        total_tagihan INTEGER NOT NULL DEFAULT 0,
        diskon_nota_1 INTEGER NOT NULL DEFAULT 0,
        diskon_nota_2 INTEGER NOT NULL DEFAULT 0,
        ppn_nominal INTEGER NOT NULL DEFAULT 0,
        total_retur_supplier INTEGER NOT NULL DEFAULT 0,
        jumlah_dibayar INTEGER NOT NULL DEFAULT 0,
        status_pembayaran TEXT NOT NULL DEFAULT 'BELUM_LUNAS',
        keterangan TEXT,
        stock_applied INTEGER NOT NULL DEFAULT 0,
        validation_snapshot_json TEXT,
        create_mutation_id TEXT,
        last_mutation_id TEXT,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        last_sync_error TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_purchases_owner_status ON local_purchases(owner_user_id, status_transaksi, updated_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_purchases_sync ON local_purchases(sync_status, updated_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_purchases_supplier ON local_purchases(idsupplier, status_pembayaran, status_transaksi)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_purchase_items (
        local_item_id INTEGER PRIMARY KEY AUTOINCREMENT,
        purchase_uuid TEXT NOT NULL,
        idproduk INTEGER NOT NULL,
        product_uuid TEXT,
        idvarian INTEGER,
        idsatuan INTEGER NOT NULL,
        product_unit_uuid TEXT,
        nama_produk TEXT NOT NULL,
        nama_satuan TEXT NOT NULL,
        qty REAL NOT NULL,
        konversi_saat_itu INTEGER NOT NULL,
        qty_dasar REAL NOT NULL,
        harga_beli_satuan INTEGER NOT NULL,
        diskon_nominal INTEGER NOT NULL DEFAULT 0,
        subtotal INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        FOREIGN KEY (purchase_uuid) REFERENCES local_purchases(purchase_uuid) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_purchase_items_purchase ON local_purchase_items(purchase_uuid, local_item_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_purchase_items_product ON local_purchase_items(idproduk, idvarian)');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_schema_migrations (
        release_key TEXT PRIMARY KEY,
        schema_version INTEGER NOT NULL,
        applied_at TEXT NOT NULL
      )
    ''');
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-stability-r3-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-stability-r5-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-barang-stability-task5-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-product-task11-category-conversion-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-kulakan-offline-k2-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-offline03-employee-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-offline04-point-reward-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-offline05-admin-attendance-local',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-offline08-local-transaction-return',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.insert(
      'local_schema_migrations',
      {
        'release_key': 'v57-5820-warehouse-offline-migration',
        'schema_version': schemaVersion,
        'applied_at': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  static Future<List<String>> _criticalSchemaIssues(Database db) async {
    const required = <String, List<String>>{
      'sync_queue': [
        'mutation_id', 'owner_user_id', 'device_uuid', 'entity_type',
        'entity_uuid', 'operation', 'status', 'depends_on_mutation_id',
        'server_ack_at'
      ],
      'local_shifts': [
        'local_uuid', 'iduser', 'opening_device_uuid', 'status_shift',
        'next_sequence', 'open_mutation_id', 'close_mutation_id',
        'sync_revision', 'sync_status'
      ],
      'local_sales': [
        'local_uuid', 'local_visible_id', 'device_uuid', 'iduser', 'shift_local_uuid',
        'shift_sequence', 'sync_status', 'app_version', 'qris_minimum_amount'
      ],
      'local_sale_items': ['item_uuid', 'sale_local_uuid', 'idproduk_satuan', 'qty'],
      'local_products': [
        'idproduk_satuan', 'idproduk', 'server_idproduk',
        'server_idproduk_satuan', 'product_uuid', 'product_unit_uuid',
        'master_sync_status', 'bentuk_sediaan', 'keterangan', 'harga_dasar', 'conversion_source'
      ],
      'local_retail_prices': [
        'idharga_ecer', 'idproduk_satuan', 'minimal_qty', 'maksimal_qty',
        'harga_satuan', 'status_aktif', 'updated_at'
      ],
      'local_warehouse_stock': [
        'idproduk', 'idvarian', 'product_uuid', 'qty_base', 'server_synced_at', 'updated_at'
      ],
      'local_stock_transfers': [
        'transfer_uuid', 'client_mutation_id', 'idproduk', 'idvarian', 'product_uuid',
        'idproduk_satuan', 'idsatuan', 'nama_satuan_snapshot', 'qty_satuan',
        'konversi_saat_itu', 'qty_base', 'warehouse_before', 'warehouse_after',
        'store_before', 'store_after', 'warehouse_unit_before', 'warehouse_unit_after',
        'store_unit_before', 'store_unit_after', 'owner_user_id', 'status',
        'created_at', 'updated_at'
      ],
      'local_stock_adjustments': [
        'adjustment_uuid', 'client_mutation_id', 'idproduk', 'idvarian', 'product_uuid',
        'idproduk_satuan', 'idsatuan', 'nama_satuan', 'mode', 'qty_satuan', 'konversi',
        'delta_base', 'warehouse_before', 'warehouse_after', 'store_current',
        'keterangan', 'owner_user_id', 'status', 'created_at', 'updated_at'
      ],
      'local_promos': ['idpromo_produk', 'idproduk_satuan', 'server_idproduk_satuan'],
      'local_master_category_conversions': [
        'local_id', 'server_id', 'conversion_uuid', 'local_category_id', 'local_unit_id',
        'category_uuid', 'unit_uuid', 'konversi', 'server_revision', 'sync_status', 'source_mutation_id'
      ],
      'local_customers': ['local_uuid', 'server_revision', 'source_mutation_id', 'point_balance_cached'],
      'local_financial_mutations': ['mutation_id', 'owner_user_id', 'entity_type', 'local_status'],
      'local_saldo_ledger': [
        'local_id', 'ledger_uuid', 'mutation_id', 'owner_user_id', 'occurred_at',
        'jenis', 'arah', 'nominal', 'metode', 'saldo_metode_sebelum',
        'saldo_metode_setelah', 'saldo_total_sebelum', 'saldo_total_setelah', 'local_status'
      ],
      'local_employees': [
        'employee_uuid', 'iduser', 'username', 'nama_lengkap', 'jabatan',
        'status_aktif', 'sync_status', 'source_mutation_id', 'updated_at'
      ],
      'local_rewards': [
        'local_id', 'reward_uuid', 'server_idhadiah', 'nama_hadiah', 'kategori',
        'poin', 'status_aktif', 'sync_status', 'source_mutation_id', 'updated_at'
      ],
      'local_point_history': [
        'local_id', 'history_uuid', 'server_idpoin', 'idcustomer', 'poin',
        'mutation_id', 'source', 'local_status', 'created_at', 'updated_at'
      ],
      'local_transaction_returns': [
        'return_uuid', 'mutation_id', 'owner_user_id', 'source_type',
        'source_entity_uuid', 'total_value', 'local_status', 'updated_at'
      ],
      'local_transaction_return_items': [
        'return_uuid', 'source_item_key', 'idproduk', 'idsatuan', 'qty',
        'konversi', 'value', 'stock_delta_base'
      ],
      'local_attendance_staff': [
        'iduser', 'nama_lengkap', 'jabatan', 'status_aktif', 'updated_at'
      ],
      'local_attendance_days': [
        'iduser', 'tanggal', 'idabsensi', 'jam_masuk', 'jam_pulang', 'status',
        'local_status', 'source_mutation_id', 'updated_at'
      ],
      'local_attendance_meta': ['singleton_id', 'last_server_now', 'device_seen_at', 'updated_at'],
      'local_purchases': [
        'local_id', 'purchase_uuid', 'server_idkulakan', 'owner_user_id',
        'status_transaksi', 'stock_applied', 'last_mutation_id', 'sync_status'
      ],
      'local_purchase_items': [
        'purchase_uuid', 'idproduk', 'idsatuan', 'qty', 'konversi_saat_itu',
        'qty_dasar', 'harga_beli_satuan', 'subtotal'
      ],
      'local_consignment_batches': ['batch_uuid', 'server_batch_id', 'qty_sisa_dasar', 'sync_status'],
      'local_owned_stock_batches': [
        'batch_uuid', 'server_idbatch', 'product_uuid', 'product_unit_uuid',
        'idproduk', 'idproduk_satuan', 'idvarian', 'nomor_batch',
        'tanggal_masuk', 'tanggal_expired', 'qty_awal_base', 'qty_sisa_base',
        'harga_beli_dasar', 'status_batch', 'source_mutation_id', 'sync_status'
      ],
      'local_master_conflicts': ['mutation_id', 'entity_type', 'resolved_at'],
      'local_setting_cache': ['setting_key', 'server_revision', 'sync_status'],
      'sync_inbox': ['stream_key', 'server_change_id', 'entity_type', 'entity_uuid', 'applied_at'],
      'sync_deferred_master_changes': ['stream_key', 'server_change_id', 'entity_type', 'entity_uuid', 'revision', 'payload_json'],
      'local_confirmed_stock_mutations': ['client_mutation_id', 'idproduk', 'qty_delta_base', 'status', 'created_at', 'applied_at'],
      'report_cache': ['cache_key', 'report_type', 'stale'],
      'local_schema_migrations': ['release_key', 'schema_version', 'applied_at'],
    };
    final issues = <String>[];
    for (final entry in required.entries) {
      if (!await _tableExists(db, entry.key)) {
        issues.add('missing_table:${entry.key}');
        continue;
      }
      final columns = await _columnNames(db, entry.key);
      for (final column in entry.value) {
        if (!columns.contains(column)) {
          issues.add('missing_column:${entry.key}.$column');
        }
      }
    }
    return issues;
  }

  static Future<void> _verifyCriticalSchema(Database db) async {
    final issues = await _criticalSchemaIssues(db);
    if (issues.isNotEmpty) {
      throw StateError(
        'Database lokal belum siap untuk V57 Stability R3: ${issues.join(', ')}. '
        'Data tidak dihapus; lakukan recovery/migration sebelum transaksi dilanjutkan.',
      );
    }
  }

  static Future<void> _createSchema(Database db, int version) async {
    await db.execute('''
      CREATE TABLE app_metadata (
        meta_key TEXT PRIMARY KEY,
        meta_value TEXT,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE local_device (
        singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
        device_uuid TEXT NOT NULL UNIQUE,
        device_code TEXT NOT NULL UNIQUE,
        device_name TEXT NOT NULL,
        app_version TEXT,
        registered_at TEXT NOT NULL,
        last_sync_at TEXT
      )
    ''');

    await db.execute('''
      CREATE TABLE local_products (
        idproduk_satuan INTEGER PRIMARY KEY,
        idproduk INTEGER NOT NULL,
        kode_produk TEXT,
        nama_produk TEXT NOT NULL,
        bentuk_sediaan TEXT,
        keterangan TEXT,
        idkategori INTEGER,
        nama_kategori TEXT,
        idgrup_varian INTEGER,
        nama_grup TEXT,
        idvarian INTEGER,
        nama_varian TEXT,
        idsatuan INTEGER NOT NULL,
        nama_satuan TEXT NOT NULL,
        konversi INTEGER NOT NULL DEFAULT 1,
        conversion_source TEXT NOT NULL DEFAULT 'DEFAULT',
        is_satuan_dasar INTEGER NOT NULL DEFAULT 0,
        harga_beli INTEGER NOT NULL DEFAULT 0,
        harga_dasar INTEGER,
        harga_ecer INTEGER NOT NULL DEFAULT 0,
        barcode TEXT,
        barcode_search_text TEXT,
        rak_toko TEXT,
        stok_minimum INTEGER NOT NULL DEFAULT 0,
        foto_produk TEXT,
        produk_aktif INTEGER NOT NULL DEFAULT 1,
        satuan_aktif INTEGER NOT NULL DEFAULT 1,
        stok_dasar REAL NOT NULL DEFAULT 0,
        stok_satuan REAL NOT NULL DEFAULT 0,
        favorite INTEGER NOT NULL DEFAULT 0,
        dapat_poin INTEGER NOT NULL DEFAULT 1,
        idgrup_satuan INTEGER,
        nama_grup_satuan TEXT,
        nama_satuan_grup TEXT,
        grup_rasio_ke_bawah REAL,
        grup_base_multiplier REAL NOT NULL DEFAULT 1,
        last_sold_at TEXT,
        master_updated_at TEXT,
        local_updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_products_search ON local_products(nama_produk, kode_produk, barcode)');
    await db.execute('CREATE INDEX idx_local_products_category ON local_products(idkategori, produk_aktif, satuan_aktif)');
    await db.execute('CREATE INDEX idx_local_products_product ON local_products(idproduk, idvarian, konversi)');
    await db.execute("CREATE UNIQUE INDEX uq_local_products_barcode ON local_products(barcode) WHERE barcode IS NOT NULL AND barcode <> ''");

    await db.execute('''
      CREATE TABLE local_product_unit_groups (
        idgrup_satuan INTEGER PRIMARY KEY,
        group_uuid TEXT,
        nama_grup TEXT NOT NULL,
        server_idproduk_canonical INTEGER,
        canonical_product_uuid TEXT,
        runtime_state TEXT NOT NULL DEFAULT 'LEGACY',
        server_revision INTEGER NOT NULL DEFAULT 1,
        canonical_prepared_at TEXT,
        canonical_activated_at TEXT,
        shared_stock_base REAL,
        stock_state TEXT,
        stock_revision INTEGER,
        stock_prepared_at TEXT,
        stock_activated_at TEXT,
        materialize_state TEXT,
        materialize_revision INTEGER,
        materialized_unit_count INTEGER NOT NULL DEFAULT 0,
        materialized_at TEXT,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        owner_user_id INTEGER,
        local_created_at TEXT,
        updated_at TEXT
      )
    ''');
    await db.execute('CREATE INDEX idx_local_product_unit_groups_name ON local_product_unit_groups(nama_grup)');
    await db.execute("CREATE UNIQUE INDEX IF NOT EXISTS uq_local_product_unit_groups_uuid ON local_product_unit_groups(group_uuid) WHERE group_uuid IS NOT NULL AND group_uuid <> ''");
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_product_unit_groups_runtime ON local_product_unit_groups(runtime_state)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_local_product_unit_groups_sync ON local_product_unit_groups(sync_status, updated_at)');

    await db.execute('''
      CREATE TABLE local_product_unit_group_members (
        idanggota INTEGER PRIMARY KEY,
        idgrup_satuan INTEGER NOT NULL,
        idproduk INTEGER NOT NULL UNIQUE,
        source_product_uuid TEXT,
        source_idproduk_satuan INTEGER,
        source_product_unit_uuid TEXT,
        source_unit_server_revision INTEGER,
        canonical_product_unit_uuid TEXT,
        canonical_conversion_uuid TEXT,
        inherited_idsatuan INTEGER,
        inherited_harga_beli INTEGER,
        inherited_harga_ecer INTEGER,
        inherited_harga_dasar INTEGER,
        planned_barcode TEXT,
        planned_barcode_search_text TEXT,
        unit_prepare_state TEXT,
        unit_prepare_revision INTEGER,
        unit_prepared_at TEXT,
        nama_satuan_grup TEXT NOT NULL,
        urutan INTEGER NOT NULL,
        rasio_ke_bawah REAL,
        base_multiplier REAL NOT NULL DEFAULT 1,
        updated_at TEXT,
        FOREIGN KEY (idgrup_satuan) REFERENCES local_product_unit_groups(idgrup_satuan) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX idx_local_product_unit_group_members_group ON local_product_unit_group_members(idgrup_satuan, urutan)');

    await db.execute('''
      CREATE TABLE local_retail_prices (
        idharga_ecer INTEGER PRIMARY KEY,
        idproduk_satuan INTEGER NOT NULL,
        minimal_qty REAL NOT NULL,
        maksimal_qty REAL,
        harga_satuan INTEGER NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        updated_at TEXT,
        FOREIGN KEY (idproduk_satuan) REFERENCES local_products(idproduk_satuan) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX idx_local_retail_lookup ON local_retail_prices(idproduk_satuan, minimal_qty, maksimal_qty, status_aktif)');

    await db.execute('''
      CREATE TABLE local_wholesale_prices (
        idharga_grosir INTEGER PRIMARY KEY,
        idproduk_satuan INTEGER NOT NULL,
        minimal_qty REAL NOT NULL,
        maksimal_qty REAL,
        harga_satuan INTEGER NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        updated_at TEXT,
        FOREIGN KEY (idproduk_satuan) REFERENCES local_products(idproduk_satuan) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX idx_local_wholesale_lookup ON local_wholesale_prices(idproduk_satuan, minimal_qty, maksimal_qty, status_aktif)');

    await db.execute('''
      CREATE TABLE local_multi_prices (
        idhargamulti INTEGER PRIMARY KEY,
        idproduk_satuan INTEGER NOT NULL,
        harga_jual INTEGER NOT NULL,
        jenis TEXT NOT NULL,
        wajib_hak_akses INTEGER NOT NULL DEFAULT 0,
        keterangan TEXT NOT NULL,
        FOREIGN KEY (idproduk_satuan) REFERENCES local_products(idproduk_satuan) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX idx_local_multi_lookup ON local_multi_prices(idproduk_satuan, jenis)');

    await db.execute('''
      CREATE TABLE local_promos (
        idpromo_produk INTEGER PRIMARY KEY,
        idpromo INTEGER NOT NULL,
        kode_promo TEXT,
        nama_event TEXT NOT NULL,
        deskripsi TEXT,
        jenis_promo TEXT NOT NULL,
        tanggal_mulai TEXT NOT NULL,
        tanggal_selesai TEXT NOT NULL,
        prioritas INTEGER NOT NULL DEFAULT 0,
        gabung_grosir INTEGER NOT NULL DEFAULT 0,
        gabung_varian INTEGER NOT NULL DEFAULT 1,
        pilih_harga_terbaik INTEGER NOT NULL DEFAULT 1,
        batas_penggunaan_per_transaksi INTEGER,
        promo_aktif INTEGER NOT NULL DEFAULT 1,
        idproduk_satuan INTEGER NOT NULL,
        idvarian INTEGER,
        minimal_qty REAL NOT NULL DEFAULT 1,
        maksimal_qty REAL,
        diskon_persen REAL NOT NULL DEFAULT 0,
        diskon_nominal INTEGER NOT NULL DEFAULT 0,
        harga_promo INTEGER NOT NULL DEFAULT 0,
        qty_beli INTEGER NOT NULL DEFAULT 0,
        qty_gratis INTEGER NOT NULL DEFAULT 0,
        idproduk_satuan_hadiah INTEGER,
        idvarian_hadiah INTEGER,
        berlaku_kelipatan INTEGER NOT NULL DEFAULT 1,
        maksimal_qty_gratis INTEGER,
        produk_promo_aktif INTEGER NOT NULL DEFAULT 1,
        updated_at TEXT,
        FOREIGN KEY (idproduk_satuan) REFERENCES local_products(idproduk_satuan) ON DELETE CASCADE
      )
    ''');
    await db.execute('CREATE INDEX idx_local_promos_lookup ON local_promos(idproduk_satuan, promo_aktif, produk_promo_aktif, tanggal_mulai, tanggal_selesai)');


    // V57 Tahap 4 - stable identity/revision master.
    await _addColumnIfMissing(db, 'local_products', 'server_idproduk', 'INTEGER');
    await _addColumnIfMissing(db, 'local_products', 'server_idproduk_satuan', 'INTEGER');
    await _addColumnIfMissing(db, 'local_products', 'product_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'product_unit_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'category_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'unit_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_products', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(db, 'local_products', 'unit_server_revision', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(db, 'local_products', 'master_sync_status', "TEXT NOT NULL DEFAULT 'SYNCED'");
    await _addColumnIfMissing(db, 'local_products', 'local_created_at', 'TEXT');
    await db.execute('CREATE INDEX idx_local_products_uuid ON local_products(product_uuid, product_unit_uuid)');
    await db.execute('CREATE INDEX idx_local_products_newest ON local_products(local_created_at DESC, idproduk DESC)');
    await _addColumnIfMissing(db, 'local_promos', 'promo_product_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_promos', 'promo_uuid', 'TEXT');
    await _addColumnIfMissing(db, 'local_promos', 'server_idpromo_produk', 'INTEGER');
    await _addColumnIfMissing(db, 'local_promos', 'server_idpromo', 'INTEGER');
    await _addColumnIfMissing(db, 'local_promos', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(db, 'local_promos', 'server_idproduk_satuan', 'INTEGER');

    await db.execute('''
      CREATE TABLE local_master_categories (
        local_id INTEGER PRIMARY KEY,
        server_id INTEGER,
        category_uuid TEXT NOT NULL UNIQUE,
        nama_kategori TEXT NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_master_categories_name ON local_master_categories(nama_kategori, status_aktif)');
    await db.execute('''
      CREATE TABLE local_master_units (
        local_id INTEGER PRIMARY KEY,
        server_id INTEGER,
        unit_uuid TEXT NOT NULL UNIQUE,
        nama_satuan TEXT NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_master_units_name ON local_master_units(nama_satuan, status_aktif)');
    await db.execute('''
      CREATE TABLE local_master_category_conversions (
        local_id INTEGER PRIMARY KEY,
        server_id INTEGER,
        conversion_uuid TEXT NOT NULL UNIQUE,
        local_category_id INTEGER NOT NULL,
        local_unit_id INTEGER NOT NULL,
        category_uuid TEXT NOT NULL,
        unit_uuid TEXT NOT NULL,
        konversi INTEGER NOT NULL,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_category_conversion_pair ON local_master_category_conversions(local_category_id, local_unit_id, status_aktif)');
    await db.execute("CREATE UNIQUE INDEX uq_local_category_conversion_active_pair ON local_master_category_conversions(local_category_id, local_unit_id) WHERE status_aktif=1");
    await db.execute('CREATE INDEX idx_local_category_conversion_sync ON local_master_category_conversions(sync_status, updated_at)');
    await db.execute('''
      CREATE TABLE local_master_conflicts (
        mutation_id TEXT PRIMARY KEY,
        entity_type TEXT NOT NULL,
        entity_uuid TEXT NOT NULL,
        operation TEXT NOT NULL,
        local_payload_json TEXT NOT NULL,
        server_payload_json TEXT,
        message TEXT NOT NULL,
        created_at TEXT NOT NULL,
        resolved_at TEXT
      )
    ''');
    await db.execute('CREATE INDEX idx_local_master_conflicts_open ON local_master_conflicts(resolved_at, created_at)');
    await db.execute('''
      CREATE TABLE sync_media_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        media_uuid TEXT NOT NULL UNIQUE,
        mutation_id TEXT NOT NULL UNIQUE,
        product_uuid TEXT NOT NULL,
        owner_user_id INTEGER NOT NULL,
        device_uuid TEXT NOT NULL,
        local_path TEXT NOT NULL,
        filename TEXT NOT NULL,
        mime_type TEXT,
        checksum_sha256 TEXT NOT NULL,
        file_size INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'pending',
        retry_count INTEGER NOT NULL DEFAULT 0,
        next_retry_at TEXT,
        last_error TEXT,
        remote_url TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        server_ack_at TEXT
      )
    ''');
    await db.execute('CREATE INDEX idx_sync_media_ready ON sync_media_queue(status, next_retry_at, created_at)');
    await db.execute('''
      CREATE TABLE local_master_stock_movements (
        movement_uuid TEXT PRIMARY KEY,
        mutation_id TEXT NOT NULL UNIQUE,
        product_uuid TEXT NOT NULL,
        ownership TEXT NOT NULL DEFAULT 'OWNED',
        qty_delta_base REAL,
        observed_qty_base REAL,
        reason TEXT NOT NULL,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE local_owned_stock_batches (
        batch_uuid TEXT PRIMARY KEY,
        server_idbatch INTEGER,
        product_uuid TEXT NOT NULL,
        product_unit_uuid TEXT NOT NULL,
        idproduk INTEGER NOT NULL,
        idproduk_satuan INTEGER NOT NULL,
        idvarian INTEGER,
        nomor_batch TEXT NOT NULL,
        tanggal_masuk TEXT NOT NULL,
        tanggal_expired TEXT,
        qty_awal_base REAL NOT NULL,
        qty_sisa_base REAL NOT NULL,
        harga_beli_dasar INTEGER NOT NULL DEFAULT 0,
        status_batch TEXT NOT NULL DEFAULT 'AKTIF',
        keterangan TEXT,
        server_revision INTEGER NOT NULL DEFAULT 0,
        source_mutation_id TEXT,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_owned_batch_product ON local_owned_stock_batches(product_uuid, idvarian, status_batch, qty_sisa_base)');
    await db.execute('CREATE INDEX idx_local_owned_batch_number ON local_owned_stock_batches(product_uuid, nomor_batch COLLATE NOCASE)');
    await db.execute('CREATE INDEX idx_local_owned_batch_mutation ON local_owned_stock_batches(source_mutation_id, sync_status)');

    await db.execute('''
      CREATE TABLE local_customers (
        local_uuid TEXT UNIQUE,
        idcustomer INTEGER UNIQUE,
        kode_customer TEXT,
        nama_customer TEXT NOT NULL,
        telepon TEXT,
        alamat TEXT,
        tipe_customer TEXT NOT NULL DEFAULT 'ECER',
        barcode TEXT,
        keterangan TEXT,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        saldo_poin INTEGER NOT NULL DEFAULT 0,
        point_balance_cached INTEGER NOT NULL DEFAULT 0,
        boleh_piutang INTEGER NOT NULL DEFAULT 0,
        limit_kredit INTEGER NOT NULL DEFAULT 0,
        termin_hari INTEGER NOT NULL DEFAULT 0,
        status_blokir_piutang INTEGER NOT NULL DEFAULT 0,
        piutang_aktif INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'synced',
        updated_at TEXT,
        PRIMARY KEY (local_uuid)
      )
    ''');
    await db.execute('CREATE INDEX idx_local_customers_search ON local_customers(nama_customer, kode_customer, telepon, barcode)');

    await db.execute('''
      CREATE TABLE local_shifts (
        local_uuid TEXT PRIMARY KEY,
        idshift INTEGER,
        kode_shift TEXT NOT NULL,
        iduser INTEGER NOT NULL,
        nama_kasir_cache TEXT,
        opening_device_uuid TEXT,
        status_shift TEXT NOT NULL,
        modal_awal INTEGER NOT NULL DEFAULT 0,
        waktu_buka TEXT NOT NULL,
        opened_at_server TEXT,
        waktu_tutup TEXT,
        next_sequence INTEGER NOT NULL DEFAULT 1,
        close_expected_sequence INTEGER,
        open_mutation_id TEXT,
        close_mutation_id TEXT,
        admin_force_close_mutation_id TEXT,
        saldo_fisik INTEGER,
        cash_in INTEGER NOT NULL DEFAULT 0,
        cash_out INTEGER NOT NULL DEFAULT 0,
        saldo_sistem INTEGER,
        selisih_kas INTEGER,
        status_rekonsiliasi TEXT NOT NULL DEFAULT 'BELUM_FINAL',
        catatan_buka TEXT,
        catatan_tutup TEXT,
        closed_by INTEGER,
        force_close_reason TEXT,
        missing_sequence_count INTEGER NOT NULL DEFAULT 0,
        sync_revision INTEGER NOT NULL DEFAULT 1,
        sync_status TEXT NOT NULL DEFAULT 'synced',
        updated_at TEXT
      )
    ''');
    await db.execute('CREATE INDEX idx_local_shifts_active ON local_shifts(iduser, status_shift)');
    await db.execute('CREATE INDEX idx_local_shifts_server ON local_shifts(idshift, sync_status)');

    await db.execute('''
      CREATE TABLE local_carts (
        cart_uuid TEXT PRIMARY KEY,
        iduser INTEGER NOT NULL,
        customer_local_uuid TEXT,
        status TEXT NOT NULL DEFAULT 'active',
        note TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        FOREIGN KEY (customer_local_uuid) REFERENCES local_customers(local_uuid) ON DELETE SET NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_carts_user_status ON local_carts(iduser, status, updated_at)');

    await db.execute('''
      CREATE TABLE local_cart_items (
        item_uuid TEXT PRIMARY KEY,
        cart_uuid TEXT NOT NULL,
        idproduk_satuan INTEGER NOT NULL,
        idproduk INTEGER NOT NULL,
        idvarian INTEGER,
        idsatuan INTEGER NOT NULL,
        nama_produk_snapshot TEXT NOT NULL,
        nama_varian_snapshot TEXT,
        nama_satuan_snapshot TEXT NOT NULL,
        barcode_snapshot TEXT,
        qty REAL NOT NULL,
        konversi INTEGER NOT NULL DEFAULT 1,
        harga_normal_satuan INTEGER NOT NULL,
        harga_jual_satuan INTEGER NOT NULL,
        harga_manual INTEGER NOT NULL DEFAULT 0,
        alasan_manual TEXT,
        idpromo INTEGER,
        promo_snapshot_json TEXT,
        is_promo_gratis INTEGER NOT NULL DEFAULT 0,
        dapat_poin_snapshot INTEGER,
        nominal_poin_eligible INTEGER,
        catatan_item TEXT,
        stok_lokal_saat_ditambah REAL NOT NULL DEFAULT 0,
        harga_sumber TEXT NOT NULL DEFAULT 'ecer',
        harga_multi_label TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        FOREIGN KEY (cart_uuid) REFERENCES local_carts(cart_uuid) ON DELETE CASCADE,
        FOREIGN KEY (idproduk_satuan) REFERENCES local_products(idproduk_satuan) ON DELETE RESTRICT
      )
    ''');
    await db.execute('CREATE UNIQUE INDEX uq_local_cart_product ON local_cart_items(cart_uuid, idproduk_satuan, harga_jual_satuan, ifnull(idpromo, 0))');

    await db.execute('''
      CREATE TABLE local_sales (
        local_uuid TEXT PRIMARY KEY,
        local_visible_id INTEGER UNIQUE,
        device_uuid TEXT NOT NULL,
        local_transaction_number TEXT NOT NULL UNIQUE,
        server_transaction_id INTEGER,
        server_transaction_number TEXT,
        iduser INTEGER NOT NULL,
        shift_local_uuid TEXT,
        idshift INTEGER,
        shift_sequence INTEGER,
        customer_local_uuid TEXT,
        idcustomer INTEGER,
        customer_snapshot_json TEXT,
        tanggal_jatuh_tempo TEXT,
        created_at_device TEXT NOT NULL,
        timezone_offset TEXT NOT NULL DEFAULT '+07:00',
        subtotal INTEGER NOT NULL,
        total_discount INTEGER NOT NULL DEFAULT 0,
        admin_fee INTEGER NOT NULL DEFAULT 0,
        qris_fee_percent REAL NOT NULL DEFAULT 0,
        qris_minimum_amount INTEGER NOT NULL DEFAULT 0,
        total INTEGER NOT NULL,
        total_bayar INTEGER NOT NULL,
        kembalian INTEGER NOT NULL DEFAULT 0,
        metode_pembayaran TEXT NOT NULL,
        payment_reference TEXT,
        payment_note TEXT,
        points_used INTEGER NOT NULL DEFAULT 0,
        points_earned INTEGER NOT NULL DEFAULT 0,
        note TEXT,
        status TEXT NOT NULL DEFAULT 'completed',
        sync_status TEXT NOT NULL DEFAULT 'pending',
        sync_attempt INTEGER NOT NULL DEFAULT 0,
        last_sync_error TEXT,
        conflict_json TEXT,
        app_version TEXT,
        synced_at TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        FOREIGN KEY (customer_local_uuid) REFERENCES local_customers(local_uuid) ON DELETE SET NULL,
        FOREIGN KEY (shift_local_uuid) REFERENCES local_shifts(local_uuid) ON DELETE SET NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_sales_status ON local_sales(sync_status, created_at_device)');
    await db.execute('CREATE INDEX idx_local_sales_user ON local_sales(iduser, created_at_device)');

    await db.execute('''
      CREATE TABLE local_sale_items (
        item_uuid TEXT PRIMARY KEY,
        sale_local_uuid TEXT NOT NULL,
        idproduk_satuan INTEGER NOT NULL,
        idproduk INTEGER NOT NULL,
        idvarian INTEGER,
        idsatuan INTEGER NOT NULL,
        nama_produk_snapshot TEXT NOT NULL,
        kode_produk_snapshot TEXT,
        nama_varian_snapshot TEXT,
        nama_satuan_snapshot TEXT NOT NULL,
        barcode_snapshot TEXT,
        qty REAL NOT NULL,
        konversi INTEGER NOT NULL DEFAULT 1,
        isi_konversi_snapshot INTEGER,
        nama_satuan_isi_snapshot TEXT,
        harga_normal_satuan INTEGER NOT NULL,
        harga_jual_satuan INTEGER NOT NULL,
        harga_manual INTEGER NOT NULL DEFAULT 0,
        alasan_manual TEXT,
        idpromo INTEGER,
        promo_snapshot_json TEXT,
        is_promo_gratis INTEGER NOT NULL DEFAULT 0,
        dapat_poin_snapshot INTEGER,
        nominal_poin_eligible INTEGER,
        catatan_item TEXT,
        subtotal INTEGER NOT NULL,
        harga_sumber TEXT NOT NULL DEFAULT 'ecer',
        harga_multi_label TEXT,
        created_at TEXT NOT NULL,
        FOREIGN KEY (sale_local_uuid) REFERENCES local_sales(local_uuid) ON DELETE CASCADE,
        FOREIGN KEY (idproduk_satuan) REFERENCES local_products(idproduk_satuan) ON DELETE RESTRICT
      )
    ''');
    await db.execute('CREATE INDEX idx_local_sale_items_sale ON local_sale_items(sale_local_uuid)');

    await db.execute('''
      CREATE TABLE local_payments (
        payment_uuid TEXT PRIMARY KEY,
        sale_local_uuid TEXT NOT NULL,
        method TEXT NOT NULL,
        amount INTEGER NOT NULL,
        change_amount INTEGER NOT NULL DEFAULT 0,
        reference TEXT,
        note TEXT,
        status TEXT NOT NULL DEFAULT 'paid',
        created_at TEXT NOT NULL,
        FOREIGN KEY (sale_local_uuid) REFERENCES local_sales(local_uuid) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE sync_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        mutation_id TEXT,
        owner_user_id INTEGER,
        device_uuid TEXT,
        entity_type TEXT NOT NULL,
        entity_uuid TEXT NOT NULL,
        operation TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        priority INTEGER NOT NULL DEFAULT 100,
        retry_count INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        last_attempt_at TEXT,
        next_retry_at TEXT,
        synced_at TEXT,
        server_ack_at TEXT,
        server_result_json TEXT,
        depends_on_mutation_id TEXT
      )
    ''');
    await db.execute('CREATE UNIQUE INDEX uq_sync_queue_mutation ON sync_queue(mutation_id) WHERE mutation_id IS NOT NULL');
    await db.execute('CREATE INDEX idx_sync_queue_ready ON sync_queue(status, next_retry_at, priority, created_at)');
    await db.execute('CREATE INDEX idx_sync_queue_owner ON sync_queue(owner_user_id, device_uuid, status, priority, created_at)');
    await db.execute('CREATE INDEX idx_sync_queue_entity ON sync_queue(entity_type, entity_uuid, created_at)');
    await db.execute('CREATE INDEX idx_sync_queue_dependency ON sync_queue(depends_on_mutation_id, status)');

    await db.execute('''
      CREATE TABLE sync_cursor (
        stream_key TEXT PRIMARY KEY,
        cursor_value INTEGER NOT NULL DEFAULT 0,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE sync_inbox (
        stream_key TEXT NOT NULL,
        server_change_id INTEGER NOT NULL,
        entity_type TEXT NOT NULL,
        entity_uuid TEXT NOT NULL,
        applied_at TEXT NOT NULL,
        PRIMARY KEY (stream_key, server_change_id)
      )
    ''');
    await db.execute('CREATE INDEX idx_sync_inbox_stream ON sync_inbox(stream_key, server_change_id)');

    await db.execute('''
      CREATE TABLE sync_deferred_master_changes (
        stream_key TEXT NOT NULL,
        server_change_id INTEGER NOT NULL,
        entity_type TEXT NOT NULL,
        entity_uuid TEXT NOT NULL,
        revision INTEGER NOT NULL DEFAULT 0,
        payload_json TEXT NOT NULL,
        received_at TEXT NOT NULL,
        last_attempt_at TEXT,
        PRIMARY KEY (stream_key, server_change_id)
      )
    ''');
    await db.execute('CREATE INDEX idx_sync_deferred_master_entity ON sync_deferred_master_changes(entity_type, entity_uuid, server_change_id)');

    await db.execute('''
      CREATE TABLE sync_probe (
        entity_uuid TEXT PRIMARY KEY,
        owner_user_id INTEGER NOT NULL,
        value_text TEXT NOT NULL,
        revision INTEGER NOT NULL DEFAULT 0,
        source TEXT NOT NULL DEFAULT 'LOCAL',
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_sync_probe_owner ON sync_probe(owner_user_id, updated_at)');

    await db.execute('''
      CREATE TABLE sync_event_log (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        entity_type TEXT,
        entity_uuid TEXT,
        event_type TEXT NOT NULL,
        message TEXT,
        detail_json TEXT,
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_sync_event_entity ON sync_event_log(entity_type, entity_uuid, created_at)');

    await db.execute('''
      CREATE TABLE local_financial_mutations (
        mutation_id TEXT PRIMARY KEY,
        entity_uuid TEXT NOT NULL,
        owner_user_id INTEGER NOT NULL,
        entity_type TEXT NOT NULL,
        operation TEXT NOT NULL,
        target_server_id INTEGER,
        payload_json TEXT NOT NULL,
        local_status TEXT NOT NULL DEFAULT 'LOCAL_PENDING',
        server_result_json TEXT,
        conflict_json TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_financial_owner_status ON local_financial_mutations(owner_user_id, local_status, created_at)');
    await db.execute('CREATE INDEX idx_local_financial_entity ON local_financial_mutations(entity_type, entity_uuid, created_at)');

    await db.execute('''
      CREATE TABLE local_financial_cache (
        cache_key TEXT PRIMARY KEY,
        payload_json TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE local_saldo_snapshot (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        payload_json TEXT NOT NULL,
        server_synced_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');


    await db.execute('''
      CREATE TABLE local_consignment_contracts (
        contract_uuid TEXT PRIMARY KEY,
        server_id INTEGER,
        idsupplier INTEGER NOT NULL,
        nama_supplier TEXT,
        nomor_kontrak TEXT,
        tanggal_mulai TEXT NOT NULL,
        tanggal_selesai TEXT,
        persen_toko REAL NOT NULL,
        persen_supplier REAL NOT NULL,
        target_qty_dasar REAL,
        status_kontrak TEXT NOT NULL DEFAULT 'AKTIF',
        catatan TEXT,
        server_revision INTEGER NOT NULL DEFAULT 0,
        source_mutation_id TEXT,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_consignment_contract_supplier ON local_consignment_contracts(idsupplier,status_kontrak)');

    await db.execute('''
      CREATE TABLE local_consignment_batches (
        batch_uuid TEXT PRIMARY KEY,
        server_batch_id INTEGER,
        contract_uuid TEXT NOT NULL,
        idsupplier INTEGER NOT NULL,
        idproduk_satuan INTEGER NOT NULL,
        idproduk INTEGER NOT NULL,
        idvarian INTEGER,
        idsatuan INTEGER NOT NULL,
        qty_awal_dasar REAL NOT NULL,
        qty_sisa_dasar REAL NOT NULL,
        harga_jual_rekomendasi INTEGER NOT NULL DEFAULT 0,
        harga_titip_satuan REAL,
        konversi_titip REAL,
        tanggal_jatuh_tempo TEXT,
        persen_toko_snapshot REAL NOT NULL,
        persen_supplier_snapshot REAL NOT NULL,
        nomor_batch TEXT,
        tanggal_expired TEXT,
        server_revision INTEGER NOT NULL DEFAULT 0,
        source_mutation_id TEXT,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        updated_at TEXT NOT NULL,
        FOREIGN KEY (contract_uuid) REFERENCES local_consignment_contracts(contract_uuid) ON DELETE RESTRICT
      )
    ''');
    await db.execute('CREATE INDEX idx_local_consignment_batch_product ON local_consignment_batches(idproduk,idvarian,qty_sisa_dasar)');
    await db.execute('CREATE INDEX idx_local_consignment_batch_supplier ON local_consignment_batches(idsupplier,contract_uuid,qty_sisa_dasar)');

    await db.execute('''
      CREATE TABLE local_consignment_liability_preview (
        idsupplier INTEGER PRIMARY KEY,
        nama_supplier TEXT,
        hutang INTEGER NOT NULL DEFAULT 0,
        kredit INTEGER NOT NULL DEFAULT 0,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE local_consignment_settings (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        prioritas_sumber TEXT NOT NULL DEFAULT 'MILIK_TOKO_DULU',
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        server_synced_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.insert('local_consignment_settings', {'id': 1, 'prioritas_sumber': 'MILIK_TOKO_DULU', 'updated_at': DateTime.now().toIso8601String()}, conflictAlgorithm: ConflictAlgorithm.ignore);

    await db.execute('''
      CREATE TABLE local_consignment_suppliers (
        idsupplier INTEGER PRIMARY KEY,
        nama_supplier TEXT NOT NULL,
        kode_supplier TEXT,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE local_consignment_sale_allocations (
        allocation_uuid TEXT PRIMARY KEY,
        sale_local_uuid TEXT NOT NULL,
        sale_item_uuid TEXT NOT NULL,
        batch_uuid TEXT,
        server_batch_id INTEGER,
        ownership TEXT NOT NULL,
        idsupplier INTEGER,
        contract_uuid TEXT,
        qty_base REAL NOT NULL,
        net_revenue INTEGER NOT NULL DEFAULT 0,
        supplier_entitlement INTEGER NOT NULL DEFAULT 0,
        store_margin INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_consignment_sale_alloc_sale ON local_consignment_sale_allocations(sale_local_uuid,sale_item_uuid)');
    await db.execute('CREATE INDEX idx_local_consignment_sale_alloc_supplier ON local_consignment_sale_allocations(idsupplier,contract_uuid)');

    // V57 Tahap 5 - Master Pendukung & Operasional Offline-First.
    await _addColumnIfMissing(db, 'local_customers', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
    await _addColumnIfMissing(db, 'local_customers', 'source_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'local_customers', 'point_balance_cached', 'INTEGER NOT NULL DEFAULT 0');
    await db.execute('''
      CREATE TABLE local_suppliers (
        supplier_uuid TEXT PRIMARY KEY,
        idsupplier INTEGER UNIQUE,
        kode_supplier TEXT,
        nama_supplier TEXT NOT NULL,
        kontak_person TEXT,
        telepon TEXT,
        alamat TEXT,
        keterangan TEXT,
        status_aktif INTEGER NOT NULL DEFAULT 1,
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_suppliers_search ON local_suppliers(nama_supplier, kode_supplier, telepon, kontak_person)');
    await db.execute('''
      CREATE TABLE local_attendance_events (
        event_uuid TEXT PRIMARY KEY,
        mutation_id TEXT NOT NULL UNIQUE,
        owner_user_id INTEGER NOT NULL,
        target_user_id INTEGER NOT NULL,
        device_uuid TEXT NOT NULL,
        event_type TEXT NOT NULL,
        attendance_date TEXT NOT NULL,
        device_time TEXT NOT NULL,
        latitude REAL,
        longitude REAL,
        accuracy_meters REAL,
        media_uuid TEXT,
        note TEXT,
        review_status TEXT NOT NULL DEFAULT 'LOCAL_PENDING',
        server_result_json TEXT,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_local_attendance_user_date ON local_attendance_events(target_user_id, attendance_date, event_type)');
    await db.execute('CREATE INDEX idx_local_attendance_sync ON local_attendance_events(sync_status, created_at)');
    await db.execute('''
      CREATE TABLE local_setting_cache (
        setting_key TEXT PRIMARY KEY,
        entity_uuid TEXT NOT NULL,
        value_json TEXT NOT NULL,
        server_revision INTEGER NOT NULL DEFAULT 0,
        sync_status TEXT NOT NULL DEFAULT 'SYNCED',
        source_mutation_id TEXT,
        server_synced_at TEXT,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE dashboard_cache (
        cache_key TEXT PRIMARY KEY,
        payload_json TEXT NOT NULL,
        server_synced_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE report_cache (
        cache_key TEXT PRIMARY KEY,
        report_type TEXT NOT NULL,
        filter_hash TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        stale INTEGER NOT NULL DEFAULT 0,
        server_synced_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX idx_report_cache_type ON report_cache(report_type, stale, updated_at)');

    await db.execute('''
      CREATE TABLE local_production_health (
        singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
        last_quick_check_at TEXT,
        last_quick_check_result TEXT,
        last_cleanup_at TEXT,
        last_cleanup_json TEXT
      )
    ''');

  }

  static Future<void> _upgradeSchema(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await db.execute("ALTER TABLE local_cart_items ADD COLUMN harga_sumber TEXT NOT NULL DEFAULT 'ecer'");
      await db.execute('ALTER TABLE local_cart_items ADD COLUMN harga_multi_label TEXT');
      await db.execute("ALTER TABLE local_sale_items ADD COLUMN harga_sumber TEXT NOT NULL DEFAULT 'ecer'");
      await db.execute('ALTER TABLE local_sale_items ADD COLUMN harga_multi_label TEXT');
    }
    if (oldVersion < 3) {
      await db.execute('ALTER TABLE local_products ADD COLUMN dapat_poin INTEGER NOT NULL DEFAULT 1');
    }
    if (oldVersion < 4) {
      await db.execute('ALTER TABLE local_multi_prices ADD COLUMN wajib_hak_akses INTEGER NOT NULL DEFAULT 0');
      await db.execute('ALTER TABLE local_cart_items ADD COLUMN alasan_manual TEXT');
      await db.execute('ALTER TABLE local_sale_items ADD COLUMN alasan_manual TEXT');
    }
    if (oldVersion < 5) {
      await db.execute('ALTER TABLE local_customers ADD COLUMN boleh_piutang INTEGER NOT NULL DEFAULT 0');
      await db.execute('ALTER TABLE local_customers ADD COLUMN limit_kredit INTEGER NOT NULL DEFAULT 0');
      await db.execute('ALTER TABLE local_customers ADD COLUMN termin_hari INTEGER NOT NULL DEFAULT 0');
      await db.execute('ALTER TABLE local_customers ADD COLUMN status_blokir_piutang INTEGER NOT NULL DEFAULT 0');
      await db.execute('ALTER TABLE local_customers ADD COLUMN piutang_aktif INTEGER NOT NULL DEFAULT 0');
    }
    if (oldVersion < 6) {
      await db.execute('ALTER TABLE local_sales ADD COLUMN tanggal_jatuh_tempo TEXT');
    }
    if (oldVersion < 7) {
      await db.execute('ALTER TABLE local_sales ADD COLUMN qris_fee_percent REAL NOT NULL DEFAULT 0');
      await db.execute("UPDATE local_sales SET qris_fee_percent = 1.5 WHERE UPPER(metode_pembayaran) = 'QRIS' AND admin_fee > 0");
    }
    if (oldVersion < 8) {
      // SQLite memakai dynamic typing: kolom INTEGER lama tetap dapat menyimpan
      // nilai REAL tanpa rebuild tabel. Schema baru memakai REAL secara eksplisit
      // untuk qty/stok; upgrade cukup menaikkan versi agar aplikasi baru tahu
      // bahwa jalur baca/tulis sudah decimal-safe.
    }
    if (oldVersion < 9) {
      await db.execute('ALTER TABLE local_products ADD COLUMN barcode_search_text TEXT');
    }
    if (oldVersion < 10) {
      await db.execute('ALTER TABLE local_cart_items ADD COLUMN dapat_poin_snapshot INTEGER');
      await db.execute('ALTER TABLE local_cart_items ADD COLUMN nominal_poin_eligible INTEGER');
      await db.execute('ALTER TABLE local_sale_items ADD COLUMN dapat_poin_snapshot INTEGER');
      await db.execute('ALTER TABLE local_sale_items ADD COLUMN nominal_poin_eligible INTEGER');

      // Cart pending lama masih boleh dilanjutkan. Karena ia belum menjadi
      // histori final, snapshot dapat diisi dari master lokal saat upgrade.
      await db.execute('''
        UPDATE local_cart_items
        SET dapat_poin_snapshot = COALESCE(
              (SELECT p.dapat_poin FROM local_products p
               WHERE p.idproduk_satuan = local_cart_items.idproduk_satuan),
              1
            )
        WHERE dapat_poin_snapshot IS NULL
      ''');
      await db.execute('''
        UPDATE local_cart_items
        SET nominal_poin_eligible = CASE
          WHEN COALESCE(dapat_poin_snapshot, 1) = 1 AND COALESCE(is_promo_gratis, 0) = 0
            THEN CAST(ROUND(qty * harga_jual_satuan) AS INTEGER)
          ELSE 0
        END
        WHERE nominal_poin_eligible IS NULL
      ''');
      // local_sale_items lama sengaja dibiarkan NULL: jangan mengarang
      // snapshot histori memakai status master produk hari ini.
    }
    if (oldVersion < 11) {
      await db.execute('ALTER TABLE local_products ADD COLUMN idgrup_satuan INTEGER');
      await db.execute('ALTER TABLE local_products ADD COLUMN nama_grup_satuan TEXT');
      await db.execute('ALTER TABLE local_products ADD COLUMN nama_satuan_grup TEXT');
      await db.execute('ALTER TABLE local_products ADD COLUMN grup_rasio_ke_bawah REAL');
      await db.execute('ALTER TABLE local_products ADD COLUMN grup_base_multiplier REAL NOT NULL DEFAULT 1');

      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_product_unit_groups (
          idgrup_satuan INTEGER PRIMARY KEY,
          group_uuid TEXT,
          nama_grup TEXT NOT NULL,
          server_idproduk_canonical INTEGER,
          canonical_product_uuid TEXT,
          runtime_state TEXT NOT NULL DEFAULT 'LEGACY',
          server_revision INTEGER NOT NULL DEFAULT 1,
          canonical_prepared_at TEXT,
          canonical_activated_at TEXT,
          updated_at TEXT
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_product_unit_groups_name ON local_product_unit_groups(nama_grup)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_product_unit_group_members (
          idanggota INTEGER PRIMARY KEY,
          idgrup_satuan INTEGER NOT NULL,
          idproduk INTEGER NOT NULL UNIQUE,
          source_product_uuid TEXT,
          nama_satuan_grup TEXT NOT NULL,
          urutan INTEGER NOT NULL,
          rasio_ke_bawah REAL,
          base_multiplier REAL NOT NULL DEFAULT 1,
          updated_at TEXT,
          FOREIGN KEY (idgrup_satuan) REFERENCES local_product_unit_groups(idgrup_satuan) ON DELETE CASCADE
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_product_unit_group_members_group ON local_product_unit_group_members(idgrup_satuan, urutan)');
    }
    if (oldVersion < 12) {
      await db.execute('ALTER TABLE local_sale_items ADD COLUMN kode_produk_snapshot TEXT');
    }
    if (oldVersion < 13) {
      // V57 Tahap 1: rebuild queue lama di dalam migration transaction SQLite.
      // Data Penjualan V56 dipertahankan; constraint entity/operation lama
      // dilepas agar outbox global nantinya dapat menyimpan beberapa mutation
      // terhadap entity yang sama tanpa menimpa histori retry/idempotency.
      await db.execute('ALTER TABLE sync_queue RENAME TO sync_queue_v12_backup');
      await db.execute('''
        CREATE TABLE sync_queue (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          mutation_id TEXT,
          owner_user_id INTEGER,
          device_uuid TEXT,
          entity_type TEXT NOT NULL,
          entity_uuid TEXT NOT NULL,
          operation TEXT NOT NULL,
          payload_json TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          priority INTEGER NOT NULL DEFAULT 100,
          retry_count INTEGER NOT NULL DEFAULT 0,
          last_error TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          last_attempt_at TEXT,
          next_retry_at TEXT,
          synced_at TEXT,
          server_ack_at TEXT,
          server_result_json TEXT
        )
      ''');
      await db.execute('''
        INSERT INTO sync_queue (
          id, mutation_id, owner_user_id, device_uuid,
          entity_type, entity_uuid, operation, payload_json, status,
          priority, retry_count, last_error, created_at, updated_at,
          last_attempt_at, next_retry_at, synced_at, server_ack_at , server_result_json
        )
        SELECT q.id,
               CASE WHEN q.entity_type = 'sale' THEN q.entity_uuid ELSE NULL END,
               CASE WHEN q.entity_type = 'sale' THEN (
                 SELECT s.iduser FROM local_sales s WHERE s.local_uuid = q.entity_uuid LIMIT 1
               ) ELSE NULL END,
               CASE WHEN q.entity_type = 'sale' THEN (
                 SELECT s.device_uuid FROM local_sales s WHERE s.local_uuid = q.entity_uuid LIMIT 1
               ) ELSE NULL END,
               q.entity_type, q.entity_uuid, q.operation, q.payload_json,
               q.status, q.priority, q.retry_count, q.last_error,
               q.created_at, q.created_at, q.last_attempt_at,
               q.next_retry_at, q.synced_at,
               CASE WHEN q.status = 'synced' THEN q.synced_at ELSE NULL END,
               NULL
        FROM sync_queue_v12_backup q
      ''');
      await db.execute('DROP TABLE sync_queue_v12_backup');
      await db.execute('CREATE UNIQUE INDEX uq_sync_queue_mutation ON sync_queue(mutation_id) WHERE mutation_id IS NOT NULL');
      await db.execute('CREATE INDEX idx_sync_queue_ready ON sync_queue(status, next_retry_at, priority, created_at)');
      await db.execute('CREATE INDEX idx_sync_queue_owner ON sync_queue(owner_user_id, device_uuid, status, priority, created_at)');
      await db.execute('CREATE INDEX idx_sync_queue_entity ON sync_queue(entity_type, entity_uuid, created_at)');

      await db.execute('''
        CREATE TABLE IF NOT EXISTS sync_cursor (
          stream_key TEXT PRIMARY KEY,
          cursor_value INTEGER NOT NULL DEFAULT 0,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS sync_inbox (
          server_change_id INTEGER PRIMARY KEY,
          stream_key TEXT NOT NULL,
          entity_type TEXT NOT NULL,
          entity_uuid TEXT NOT NULL,
          applied_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_inbox_stream ON sync_inbox(stream_key, server_change_id)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS sync_probe (
          entity_uuid TEXT PRIMARY KEY,
          owner_user_id INTEGER NOT NULL,
          value_text TEXT NOT NULL,
          revision INTEGER NOT NULL DEFAULT 0,
          source TEXT NOT NULL DEFAULT 'LOCAL',
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_probe_owner ON sync_probe(owner_user_id, updated_at)');
    }
    if (oldVersion < 14) {
      await _addColumnIfMissing(db, 'sync_queue', 'depends_on_mutation_id', 'TEXT');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_queue_dependency ON sync_queue(depends_on_mutation_id, status)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_financial_mutations (
          mutation_id TEXT PRIMARY KEY,
          entity_uuid TEXT NOT NULL,
          owner_user_id INTEGER NOT NULL,
          entity_type TEXT NOT NULL,
          operation TEXT NOT NULL,
          target_server_id INTEGER,
          payload_json TEXT NOT NULL,
          local_status TEXT NOT NULL DEFAULT 'LOCAL_PENDING',
          server_result_json TEXT,
          conflict_json TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_financial_owner_status ON local_financial_mutations(owner_user_id, local_status, created_at)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_financial_entity ON local_financial_mutations(entity_type, entity_uuid, created_at)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_financial_cache (
          cache_key TEXT PRIMARY KEY,
          payload_json TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_saldo_snapshot (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          payload_json TEXT NOT NULL,
          server_synced_at TEXT,
          updated_at TEXT NOT NULL
        )
      ''');
    }

    if (oldVersion < 15) {
      await _addColumnIfMissing(db, 'local_shifts', 'nama_kasir_cache', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'opening_device_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'opened_at_server', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'next_sequence', 'INTEGER NOT NULL DEFAULT 1');
      await _addColumnIfMissing(db, 'local_shifts', 'close_expected_sequence', 'INTEGER');
      await _addColumnIfMissing(db, 'local_shifts', 'open_mutation_id', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'close_mutation_id', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'admin_force_close_mutation_id', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'saldo_fisik', 'INTEGER');
      await _addColumnIfMissing(db, 'local_shifts', 'cash_in', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumnIfMissing(db, 'local_shifts', 'cash_out', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumnIfMissing(db, 'local_shifts', 'saldo_sistem', 'INTEGER');
      await _addColumnIfMissing(db, 'local_shifts', 'selisih_kas', 'INTEGER');
      await _addColumnIfMissing(db, 'local_shifts', 'status_rekonsiliasi', "TEXT NOT NULL DEFAULT 'BELUM_FINAL'");
      await _addColumnIfMissing(db, 'local_shifts', 'catatan_buka', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'catatan_tutup', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'closed_by', 'INTEGER');
      await _addColumnIfMissing(db, 'local_shifts', 'force_close_reason', 'TEXT');
      await _addColumnIfMissing(db, 'local_shifts', 'missing_sequence_count', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumnIfMissing(db, 'local_shifts', 'sync_revision', 'INTEGER NOT NULL DEFAULT 1');
      await _addColumnIfMissing(db, 'local_sales', 'shift_sequence', 'INTEGER');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_shifts_server ON local_shifts(idshift, sync_status)');
      // Histori shift lama hasil bootstrap server disimpan sebagai legacy;
      // shift baru selalu UUID lokal murni dan mode kas terpisah per user.
      await db.execute("UPDATE local_shifts SET status_shift='OPEN' WHERE status_shift='BUKA'");
      await db.execute("UPDATE local_shifts SET status_shift='CLOSED' WHERE status_shift='TUTUP'");
    }

    if (oldVersion < 16) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_consignment_contracts (
          contract_uuid TEXT PRIMARY KEY,
          server_id INTEGER,
          idsupplier INTEGER NOT NULL,
          nama_supplier TEXT,
          nomor_kontrak TEXT,
          tanggal_mulai TEXT NOT NULL,
          tanggal_selesai TEXT,
          persen_toko REAL NOT NULL,
          persen_supplier REAL NOT NULL,
          status_kontrak TEXT NOT NULL DEFAULT 'AKTIF',
          catatan TEXT,
          server_revision INTEGER NOT NULL DEFAULT 0,
          source_mutation_id TEXT,
          sync_status TEXT NOT NULL DEFAULT 'pending',
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_consignment_contract_supplier ON local_consignment_contracts(idsupplier,status_kontrak)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_consignment_batches (
          batch_uuid TEXT PRIMARY KEY,
          server_batch_id INTEGER,
          contract_uuid TEXT NOT NULL,
          idsupplier INTEGER NOT NULL,
          idproduk_satuan INTEGER NOT NULL,
          idproduk INTEGER NOT NULL,
          idvarian INTEGER,
          idsatuan INTEGER NOT NULL,
          qty_awal_dasar REAL NOT NULL,
          qty_sisa_dasar REAL NOT NULL,
          harga_jual_rekomendasi INTEGER NOT NULL DEFAULT 0,
          harga_titip_satuan REAL,
          konversi_titip REAL,
          tanggal_jatuh_tempo TEXT,
          persen_toko_snapshot REAL NOT NULL,
          persen_supplier_snapshot REAL NOT NULL,
          nomor_batch TEXT,
          tanggal_expired TEXT,
          server_revision INTEGER NOT NULL DEFAULT 0,
          source_mutation_id TEXT,
          sync_status TEXT NOT NULL DEFAULT 'pending',
          updated_at TEXT NOT NULL,
          FOREIGN KEY (contract_uuid) REFERENCES local_consignment_contracts(contract_uuid) ON DELETE RESTRICT
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_consignment_batch_product ON local_consignment_batches(idproduk,idvarian,qty_sisa_dasar)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_consignment_batch_supplier ON local_consignment_batches(idsupplier,contract_uuid,qty_sisa_dasar)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_consignment_liability_preview (
          idsupplier INTEGER PRIMARY KEY,
          nama_supplier TEXT,
          hutang INTEGER NOT NULL DEFAULT 0,
          kredit INTEGER NOT NULL DEFAULT 0,
          updated_at TEXT NOT NULL
        )
      ''');

      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_consignment_settings (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          prioritas_sumber TEXT NOT NULL DEFAULT 'MILIK_TOKO_DULU',
          server_revision INTEGER NOT NULL DEFAULT 0,
          sync_status TEXT NOT NULL DEFAULT 'SYNCED',
          source_mutation_id TEXT,
          server_synced_at TEXT,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.insert('local_consignment_settings', {'id': 1, 'prioritas_sumber': 'MILIK_TOKO_DULU', 'updated_at': DateTime.now().toIso8601String()}, conflictAlgorithm: ConflictAlgorithm.ignore);
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_consignment_suppliers (
          idsupplier INTEGER PRIMARY KEY,
          nama_supplier TEXT NOT NULL,
          kode_supplier TEXT,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_consignment_sale_allocations (
          allocation_uuid TEXT PRIMARY KEY,
          sale_local_uuid TEXT NOT NULL,
          sale_item_uuid TEXT NOT NULL,
          batch_uuid TEXT,
          server_batch_id INTEGER,
          ownership TEXT NOT NULL,
          idsupplier INTEGER,
          contract_uuid TEXT,
          qty_base REAL NOT NULL,
          net_revenue INTEGER NOT NULL DEFAULT 0,
          supplier_entitlement INTEGER NOT NULL DEFAULT 0,
          store_margin INTEGER NOT NULL DEFAULT 0,
          sync_status TEXT NOT NULL DEFAULT 'pending',
          created_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_consignment_sale_alloc_sale ON local_consignment_sale_allocations(sale_local_uuid,sale_item_uuid)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_consignment_sale_alloc_supplier ON local_consignment_sale_allocations(idsupplier,contract_uuid)');
    }

    if (oldVersion < 17) {
      await _addColumnIfMissing(db, 'local_products', 'server_idproduk', 'INTEGER');
      await _addColumnIfMissing(db, 'local_products', 'server_idproduk_satuan', 'INTEGER');
      await _addColumnIfMissing(db, 'local_products', 'product_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_products', 'product_unit_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_products', 'category_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_products', 'unit_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_products', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumnIfMissing(db, 'local_products', 'unit_server_revision', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumnIfMissing(db, 'local_products', 'master_sync_status', "TEXT NOT NULL DEFAULT 'SYNCED'");
      await _addColumnIfMissing(db, 'local_products', 'local_created_at', 'TEXT');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_products_uuid ON local_products(product_uuid, product_unit_uuid)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_products_newest ON local_products(local_created_at DESC, idproduk DESC)');
      await _addColumnIfMissing(db, 'local_promos', 'promo_product_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_promos', 'promo_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_promos', 'server_idpromo_produk', 'INTEGER');
      await _addColumnIfMissing(db, 'local_promos', 'server_idpromo', 'INTEGER');
      await _addColumnIfMissing(db, 'local_promos', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_master_categories (
          local_id INTEGER PRIMARY KEY, server_id INTEGER, category_uuid TEXT NOT NULL UNIQUE,
          nama_kategori TEXT NOT NULL, status_aktif INTEGER NOT NULL DEFAULT 1,
          server_revision INTEGER NOT NULL DEFAULT 0, sync_status TEXT NOT NULL DEFAULT 'SYNCED',
          source_mutation_id TEXT, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_master_categories_name ON local_master_categories(nama_kategori, status_aktif)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_master_units (
          local_id INTEGER PRIMARY KEY, server_id INTEGER, unit_uuid TEXT NOT NULL UNIQUE,
          nama_satuan TEXT NOT NULL, status_aktif INTEGER NOT NULL DEFAULT 1,
          server_revision INTEGER NOT NULL DEFAULT 0, sync_status TEXT NOT NULL DEFAULT 'SYNCED',
          source_mutation_id TEXT, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_master_units_name ON local_master_units(nama_satuan, status_aktif)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_master_conflicts (
          mutation_id TEXT PRIMARY KEY, entity_type TEXT NOT NULL, entity_uuid TEXT NOT NULL,
          operation TEXT NOT NULL, local_payload_json TEXT NOT NULL, server_payload_json TEXT,
          message TEXT NOT NULL, created_at TEXT NOT NULL, resolved_at TEXT
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_master_conflicts_open ON local_master_conflicts(resolved_at, created_at)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS sync_media_queue (
          id INTEGER PRIMARY KEY AUTOINCREMENT, media_uuid TEXT NOT NULL UNIQUE, mutation_id TEXT NOT NULL UNIQUE,
          product_uuid TEXT NOT NULL, owner_user_id INTEGER NOT NULL, device_uuid TEXT NOT NULL,
          local_path TEXT NOT NULL, filename TEXT NOT NULL, mime_type TEXT, checksum_sha256 TEXT NOT NULL,
          file_size INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT 'pending', retry_count INTEGER NOT NULL DEFAULT 0,
          next_retry_at TEXT, last_error TEXT, remote_url TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, server_ack_at TEXT
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_media_ready ON sync_media_queue(status, next_retry_at, created_at)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_master_stock_movements (
          movement_uuid TEXT PRIMARY KEY, mutation_id TEXT NOT NULL UNIQUE, product_uuid TEXT NOT NULL,
          ownership TEXT NOT NULL DEFAULT 'OWNED', qty_delta_base REAL, observed_qty_base REAL,
          reason TEXT NOT NULL, sync_status TEXT NOT NULL DEFAULT 'pending', created_at TEXT NOT NULL, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        INSERT OR IGNORE INTO local_master_categories(local_id,server_id,category_uuid,nama_kategori,status_aktif,server_revision,sync_status,updated_at)
        SELECT -idkategori, idkategori, 'legacy-category:' || idkategori, MAX(nama_kategori), 1, 0, 'SYNCED', MAX(local_updated_at)
        FROM local_products WHERE idkategori IS NOT NULL AND idkategori > 0 GROUP BY idkategori
      ''');
      await db.execute('''
        INSERT OR IGNORE INTO local_master_units(local_id,server_id,unit_uuid,nama_satuan,status_aktif,server_revision,sync_status,updated_at)
        SELECT -idsatuan, idsatuan, 'legacy-unit:' || idsatuan, MAX(nama_satuan), 1, 0, 'SYNCED', MAX(local_updated_at)
        FROM local_products WHERE idsatuan > 0 GROUP BY idsatuan
      ''');
      await db.execute("UPDATE local_products SET server_idproduk=CASE WHEN idproduk>0 THEN idproduk ELSE server_idproduk END, server_idproduk_satuan=CASE WHEN idproduk_satuan>0 THEN idproduk_satuan ELSE server_idproduk_satuan END, local_created_at=COALESCE(local_created_at, master_updated_at, local_updated_at)");
      // Satu kali bootstrap setelah upgrade diperlukan untuk memetakan UUID
      // server existing. Sesudah itu normal path kembali incremental cursor.
      await db.insert('app_metadata', {
        'meta_key': 'sync_token',
        'meta_value': '',
        'updated_at': DateTime.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }


    if (oldVersion < 18) {
      await _addColumnIfMissing(db, 'local_customers', 'server_revision', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumnIfMissing(db, 'local_customers', 'source_mutation_id', 'TEXT');
    await _addColumnIfMissing(db, 'local_customers', 'point_balance_cached', 'INTEGER NOT NULL DEFAULT 0');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_suppliers (
          supplier_uuid TEXT PRIMARY KEY, idsupplier INTEGER UNIQUE, kode_supplier TEXT,
          nama_supplier TEXT NOT NULL, kontak_person TEXT, telepon TEXT, alamat TEXT, keterangan TEXT,
          status_aktif INTEGER NOT NULL DEFAULT 1, server_revision INTEGER NOT NULL DEFAULT 0,
          sync_status TEXT NOT NULL DEFAULT 'SYNCED', source_mutation_id TEXT, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_suppliers_search ON local_suppliers(nama_supplier, kode_supplier, telepon, kontak_person)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_attendance_events (
          event_uuid TEXT PRIMARY KEY, mutation_id TEXT NOT NULL UNIQUE, owner_user_id INTEGER NOT NULL,
          target_user_id INTEGER NOT NULL, device_uuid TEXT NOT NULL, event_type TEXT NOT NULL,
          attendance_date TEXT NOT NULL, device_time TEXT NOT NULL, latitude REAL, longitude REAL,
          accuracy_meters REAL, media_uuid TEXT, note TEXT, review_status TEXT NOT NULL DEFAULT 'LOCAL_PENDING',
          server_result_json TEXT, sync_status TEXT NOT NULL DEFAULT 'pending', created_at TEXT NOT NULL, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_attendance_user_date ON local_attendance_events(target_user_id, attendance_date, event_type)');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_attendance_sync ON local_attendance_events(sync_status, created_at)');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_setting_cache (
          setting_key TEXT PRIMARY KEY, entity_uuid TEXT NOT NULL, value_json TEXT NOT NULL,
          server_revision INTEGER NOT NULL DEFAULT 0, sync_status TEXT NOT NULL DEFAULT 'SYNCED',
          source_mutation_id TEXT, server_synced_at TEXT, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS dashboard_cache (
          cache_key TEXT PRIMARY KEY, payload_json TEXT NOT NULL, server_synced_at TEXT NOT NULL, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS report_cache (
          cache_key TEXT PRIMARY KEY, report_type TEXT NOT NULL, filter_hash TEXT NOT NULL,
          payload_json TEXT NOT NULL, stale INTEGER NOT NULL DEFAULT 0,
          server_synced_at TEXT NOT NULL, updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_report_cache_type ON report_cache(report_type, stale, updated_at)');
    }

    if (oldVersion < 19) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS local_production_health (
          singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
          last_quick_check_at TEXT,
          last_quick_check_result TEXT,
          last_cleanup_at TEXT,
          last_cleanup_json TEXT
        )
      ''');
    }

    if (oldVersion < 20) {
      // local_promos sudah dipakai kode INSERT dengan kolom
      // server_idproduk_satuan (lihat local_product_repository.dart) sejak
      // migrasi V57 Tahap 4 (oldVersion < 17), tapi kolomnya cuma ditambah
      // ke local_products, bukan local_promos -- sinkronisasi promo gagal
      // dengan SQLITE_ERROR "no column named server_idproduk_satuan".
      await _addColumnIfMissing(db, 'local_promos', 'server_idproduk_satuan', 'INTEGER');
    }

    if (oldVersion < 21) {
      // Stability R1: safe, additive repair only. Never delete/rebuild business
      // rows here. This also records the local release marker used by diagnostics.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 22) {
      // Stability R3 column introduction. Existing local QRIS sales predate
      // the threshold rule, so historical rows keep threshold=0.
      await _addColumnIfMissing(db, 'local_sales', 'qris_minimum_amount', 'INTEGER NOT NULL DEFAULT 0');
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 23) {
      // Stability R5: preserve the exact historical QRIS rule around the local
      // R3 cutover. Rows created before the R3 marker used percentage-only fee
      // (threshold=0); rows created afterwards retain their captured snapshot.
      await _addColumnIfMissing(db, 'local_sales', 'qris_minimum_amount', 'INTEGER NOT NULL DEFAULT 0');
      final marker = await db.query(
        'local_schema_migrations',
        columns: ['applied_at'],
        where: 'release_key=?',
        whereArgs: ['v57-stability-r3-local'],
        limit: 1,
      );
      final cutover = marker.isEmpty ? DateTime.now().toIso8601String() : marker.first['applied_at']?.toString();
      if (cutover != null && cutover.isNotEmpty) {
        await db.rawUpdate(
          "UPDATE local_sales SET qris_minimum_amount=0 WHERE UPPER(metode_pembayaran)='QRIS' AND datetime(created_at_device) < datetime(?)",
          [cutover],
        );
      }
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 24) {
      // Target kuantitas opsional per Kontrak Konsinyasi -- begitu total
      // barang masuk mencapai target, kontrak otomatis dikunci (SELESAI)
      // supaya tombol "Barang Masuk" tidak bisa dipakai lagi untuk kontrak
      // itu. NULL berarti tanpa batas (kontrak lama tetap terbuka).
      await _addColumnIfMissing(db, 'local_consignment_contracts', 'target_qty_dasar', 'REAL');
    }

    if (oldVersion < 25) {
      // GB-02: metadata canonical product untuk Grup Produk. Ini murni
      // fondasi; runtime transaksi/stok masih memakai perilaku legacy sampai
      // task aktivasi group canonical selesai.
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'group_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'server_idproduk_canonical', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'canonical_product_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'runtime_state', "TEXT NOT NULL DEFAULT 'LEGACY'");
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'server_revision', 'INTEGER NOT NULL DEFAULT 1');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'canonical_prepared_at', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'canonical_activated_at', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'source_product_uuid', 'TEXT');
      await db.execute("CREATE UNIQUE INDEX IF NOT EXISTS uq_local_product_unit_groups_uuid ON local_product_unit_groups(group_uuid) WHERE group_uuid IS NOT NULL AND group_uuid <> ''");
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_product_unit_groups_runtime ON local_product_unit_groups(runtime_state)');
    }

    if (oldVersion < 26) {
      // GB-03: prepared shared-stock snapshot untuk canonical Grup Produk.
      // Hanya metadata; local_products/tbstock equivalent runtime belum diubah.
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'shared_stock_base', 'REAL');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'stock_state', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'stock_revision', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'stock_prepared_at', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'stock_activated_at', 'TEXT');
    }

    if (oldVersion < 27) {
      // GB-04: snapshot satuan canonical PREPARED. Barcode masih planned
      // sampai task cutover supaya tidak bentrok dengan source yang masih aktif.
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'source_idproduk_satuan', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'source_product_unit_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'source_unit_server_revision', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'canonical_product_unit_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'canonical_conversion_uuid', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'inherited_idsatuan', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'inherited_harga_beli', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'inherited_harga_ecer', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'inherited_harga_dasar', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'planned_barcode', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'planned_barcode_search_text', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'unit_prepare_state', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'unit_prepare_revision', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_group_members', 'unit_prepared_at', 'TEXT');
    }

    if (oldVersion < 28) {
      // GB-05: canonical runtime rows sudah dimaterialisasi tetapi masih
      // inactive/CUTOVER-READY. Source, barcode aktif, dan stok belum dipindah.
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'materialize_state', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'materialize_revision', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'materialized_unit_count', 'INTEGER NOT NULL DEFAULT 0');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'materialized_at', 'TEXT');
    }

    if (oldVersion < 29) {
      // GB-09: durable local administration state for Product Groups.
      // Canonical stock remains server-authoritative until ACK/pull.
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'sync_status', "TEXT NOT NULL DEFAULT 'SYNCED'");
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'source_mutation_id', 'TEXT');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'owner_user_id', 'INTEGER');
      await _addColumnIfMissing(db, 'local_product_unit_groups', 'local_created_at', 'TEXT');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_local_product_unit_groups_sync ON local_product_unit_groups(sync_status, updated_at)');
    }

    if (oldVersion < 30) {
      // Barang Stability Task 1: field yang sudah ada di UI/API harus ikut
      // dipersistenkan di projection SQLite. Migrasi hanya ADD COLUMN; tidak
      // membuang transaksi, stok, outbox, atau data lama.
      await _addColumnIfMissing(db, 'local_products', 'bentuk_sediaan', 'TEXT');
      await _addColumnIfMissing(db, 'local_products', 'keterangan', 'TEXT');
      await _addColumnIfMissing(db, 'local_products', 'harga_dasar', 'INTEGER');
      await db.rawUpdate('UPDATE local_products SET harga_dasar=harga_beli WHERE harga_dasar IS NULL');
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 31) {
      // Barang Stability Task 2: inbox lama memakai change_id sebagai PK
      // global. Stream per-user harus diisolasi agar change_id yang sama dari
      // user/stream lain tidak dianggap sudah pernah diterapkan.
      await db.execute('ALTER TABLE sync_inbox RENAME TO sync_inbox_v30_backup');
      await db.execute('''
        CREATE TABLE sync_inbox (
          stream_key TEXT NOT NULL,
          server_change_id INTEGER NOT NULL,
          entity_type TEXT NOT NULL,
          entity_uuid TEXT NOT NULL,
          applied_at TEXT NOT NULL,
          PRIMARY KEY (stream_key, server_change_id)
        )
      ''');
      await db.execute('''
        INSERT OR IGNORE INTO sync_inbox(stream_key, server_change_id, entity_type, entity_uuid, applied_at)
        SELECT stream_key, server_change_id, entity_type, entity_uuid, applied_at
        FROM sync_inbox_v30_backup
      ''');
      await db.execute('DROP TABLE sync_inbox_v30_backup');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_sync_inbox_stream ON sync_inbox(stream_key, server_change_id)');
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 32) {
      // Barang Stability Task 5: additive only. Receipt Tambah Stok tidak
      // mengubah transaksi/stok/outbox lama; hanya mencegah crash-window
      // antara ACK server dan update cache SQLite.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 33) {
      // Task 11Q-4 hanya menambah ledger batch OWNED lokal. Tidak ada tabel
      // transaksi/stok lama yang dibangun ulang atau dihapus.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 34) {
      // Produk Task 11: projection durable Konversi per Kategori + provenance
      // konversi produk. Additive only; queue/transaksi/stok existing tidak dibangun ulang.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 35) {
      // Kulakan Offline K2: hanya menambah projection transaksi pembelian
      // lokal. Tidak menghapus/mereset transaksi, stok, atau pending queue.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 36) {
      // OFFLINE-02 Saldo Toko: tambah ledger lokal sebagai projection pending.
      // Tidak mengubah/menghapus transaksi, snapshot, atau outbox existing.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 37) {
      // OFFLINE-03 Pegawai/Petugas: additive cache profil non-sensitif saja.
      // Tidak menyimpan password/PIN dan tidak membangun ulang tabel lama.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 38) {
      // OFFLINE-04 Poin & Hadiah: additive cache master hadiah + riwayat poin
      // lokal. Tidak mereset customer, poin, hadiah, ataupun outbox existing.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 39) {
      // OFFLINE-05 Absensi Admin: additive cache/projection saja. Event ledger
      // lama, transaksi, dan pending outbox tidak pernah dibangun ulang.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 40) {
      // OFFLINE-08: tabel retur lokal additive-only. Tidak membangun ulang SALE,
      // Kulakan, stok, ledger finansial, atau pending outbox existing.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 41) {
      // OFFLINE-09: local_visible_id untuk transaksi Piutang SALE murni lokal.
      // Additive only; tidak menyentuh ID server, stok, atau pending queue.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 42) {
      // OFFLINE-10 Setting Konsinyasi + Shift Admin: hanya metadata durable
      // tambahan. Tidak membangun ulang Shift/Konsinyasi atau menghapus outbox.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 43) {
      // V57-5767: metadata snapshot isi kemasan untuk Nota Penjualan.
      // Hanya ADD COLUMN nullable; histori, stok, harga, dan pending outbox
      // existing tidak dihitung ulang atau dimodifikasi.
      await _addColumnIfMissing(db, 'local_sale_items', 'isi_konversi_snapshot', 'INTEGER');
      await _addColumnIfMissing(db, 'local_sale_items', 'nama_satuan_isi_snapshot', 'TEXT');
    }

    if (oldVersion < 44) {
      // V57-5808: harga bertingkat ECER additive-only. Harga grosir lama,
      // Harga Multi, transaksi, poin, stok, dan pending outbox tidak diubah.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 45) {
      // V57-5810: gudang adalah saldo baru. Stok existing TIDAK dipindahkan;
      // seluruh stok lama tetap menjadi stok Toko agar POS/retur/void tetap
      // identik setelah upgrade. Pembelian baru mulai mengisi Gudang.
      await _ensureStabilitySchema(db);
    }

    if (oldVersion < 46) {
      // V57-5820: perbaikan migration untuk fitur Gudang offline yang mulai
      // memakai metadata satuan pada local_stock_transfers serta tabel
      // local_stock_adjustments. Additive-only: tidak menghapus/menghitung ulang
      // stok, transaksi, session, atau outbox yang sudah ada.
      await _ensureStabilitySchema(db);
    }
    if (oldVersion < 47) {
      // V63: snapshot modal supplier per satuan. NULL untuk data lama.
      // TIDAK menyentuh Harga Dasar, transaksi, atau saldo existing.
      await _addColumnIfMissing(db, 'local_consignment_batches', 'harga_titip_satuan', 'REAL');
      await _addColumnIfMissing(db, 'local_consignment_batches', 'konversi_titip', 'REAL');
      await _addColumnIfMissing(db, 'local_consignment_batches', 'tanggal_jatuh_tempo', 'TEXT');
    }
  }
}
