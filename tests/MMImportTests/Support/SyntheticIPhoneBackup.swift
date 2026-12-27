import CSQLite
import Foundation

/// The synthetic Android backup as the iPhone app writes it: the same entries, accounts and
/// identifiers in the iPhone's own tables (docs/compatibility/money-manager-ios.schema.sql).
/// No real data.
enum SyntheticIPhoneBackup {
  /// `androidChanges` is run on the Android backup before it moves to the iPhone, and
  /// `changes` on the iPhone one.
  static func write(
    to url: URL, includingTransfers: Bool = true, marker: String? = nil,
    androidChanges: String? = nil, changes: String? = nil
  ) throws {
    let android = url.deletingLastPathComponent()
      .appendingPathComponent("\(UUID().uuidString).android")
    defer { try? FileManager.default.removeItem(at: android) }
    try SyntheticV19Backup.write(
      to: android, includingTransfers: includingTransfers, marker: marker, changes: androidChanges)
    let repository = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    let ddl = try String(
      contentsOf: repository.appendingPathComponent(
        "docs/compatibility/money-manager-ios.schema.sql"), encoding: .utf8)
    try execute(url, ddl)
    try execute(url, "ATTACH '\(android.path)' AS android;" + move + "DETACH android;")
    if let changes { try execute(url, changes) }
  }

  /// One more iPhone expense on the wallet. `date` is in seconds from 2001.
  static func expense(
    _ uid: String, amount: String, day: String = "2025-02-05", date: String = "760412800",
    category: String = "cat-snacks", deleted: String = "NULL", type: String = "1"
  ) -> String {
    """
    INSERT INTO ZINOUTCOME (Z_ENT, Z_OPT, ZUID, ZASSETUID, ZCATEGORYUID, ZCURRENCYUID, ZDO_TYPE,
      ZAMOUNT, ZAMOUNTSUB, ZAMOUNTACCOUNT, ZDATE, ZTXDATESTR, ZCONTENT, ZMEMO, ZISDEL, ZUTIME)
    VALUES (11, 1, '\(uid)', 'acct-a', '\(category)', 'cur-main', '\(type)', \(amount), \(amount),
      \(amount), \(date), '\(day)', '', '', \(deleted), 1738720000000);
    """
  }

  static func execute(_ url: URL, _ sql: String) throws {
    var database: OpaquePointer?
    guard
      sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        == SQLITE_OK,
      let database
    else { throw SyntheticV19BackupError.sqlite }
    defer { sqlite3_close(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
      throw SyntheticV19BackupError.sqlite
    }
  }

  /// Amounts become binary64 and lose their text, dates become whole seconds from 2001, and the
  /// day moves to `ZTXDATESTR`. `ZMONEY` stays empty.
  private static let move = """
    INSERT INTO Z_METADATA VALUES (1, 'synthetic', x'00');
    INSERT INTO Z_PRIMARYKEY VALUES (1, 'Asset', 0, 1), (11, 'InOutCome', 0, 1);
    INSERT INTO ZASSETGROUP (Z_ENT, Z_OPT, ZUID, ZASSETGROUPNAME, ZSTATUS, ZORDER, ZISDEL)
      SELECT 2, 1, uid, ACC_GROUP_NAME, TYPE, ORDERSEQ, IS_DEL FROM android.ASSETGROUP;
    INSERT INTO ZCURRENCY (Z_ENT, Z_OPT, ZUID, ZISO, ZMAINISO, ZPOINT, ZISMAINCURRENCY, ZRATE)
      SELECT 8, 1, uid, ISO, MAIN_ISO, DECIMAL_POINT, IS_MAIN_CURRENCY, RATE FROM android.CURRENCY;
    INSERT INTO ZASSET (Z_ENT, Z_OPT, ZUID, ZNICNAME, ZGROUPUID, ZCURRENCYUID, ZCARDASSETUID,
        ZORDER, ZZDATA, ZZDATA2, ZISDEL, ZISREFLECT)
      SELECT 1, 1, uid, NIC_NAME, groupUid, currencyUid, cardAssetUid, ORDERSEQ, ZDATA, ZDATA2,
        CAST(coalesce(ZDATA, 0) AS INTEGER), coalesce(ZDATA2, '0') = '1' FROM android.ASSETS;
    INSERT INTO ZCATEGORY (Z_ENT, Z_OPT, ZUID, ZNAME, ZDOTYPE, ZSTATUS, ZPUID, ZORDER, ZISDEL)
      SELECT 5, 1, uid, NAME, TYPE, STATUS, CASE pUid WHEN '0' THEN '' ELSE pUid END, ORDERSEQ,
        C_IS_DEL FROM android.ZCATEGORY;
    INSERT INTO ZINOUTCOME (Z_ENT, Z_OPT, ZUID, ZASSETUID, ZTOASSETUID, ZCATEGORYUID,
        ZCURRENCYUID, ZDO_TYPE, ZAMOUNT, ZAMOUNTSUB, ZAMOUNTACCOUNT, ZDATE, ZTXDATESTR, ZCONTENT,
        ZMEMO, ZISDEL, ZUTIME, ZTXUIDTRANS, ZTXUIDFEE)
      SELECT 11, 1, uid, assetUid, toAssetUid, ctgUid, currencyUid, DO_TYPE,
        CAST(ZMONEY AS REAL), CAST(ZMONEY AS REAL), CAST(ZMONEY AS REAL),
        CAST(ZDATE AS INTEGER) / 1000 - 978307200, WDATE, ZCONTENT, ZDATA, IS_DEL, UTIME,
        txUidTrans, txUidFee
      FROM android.INOUTCOME ORDER BY AID;
    INSERT INTO ZREPEATTRANSACTION (Z_ENT, Z_OPT, ZUID, ZISDEL, ZENDDATE, ZNEXTDATE, ZDOTYPE,
        ZREPEATTYPE, ZASSETUID, ZTOASSETUID, ZCATEGORYUID, ZCURRENCYUID, ZAMOUNTSUB, ZMEMO, ZPAYEE)
      SELECT 14, 1, uid, IS_DEL, END_DATE, NEXT_DATE, DO_TYPE, REPEAT_TYPE, assetUid, toAssetUid,
        ctgUid, currencyUid, AMOUNT_SUB, MEMO, PAYEE FROM android.REPEATTRANSACTION;
    INSERT INTO ZPHOTO (Z_ENT, Z_OPT, ZUID, ZISDEL, ZTXUID, ZFILESIZE, ZFILEPATH, ZFILENAME)
      SELECT 13, 1, uid, IS_DEL, txUid, FILE_SIZE, FILE_PATH, FILE_NAME FROM android.PHOTO;
    INSERT INTO ZETC (Z_ENT, Z_OPT, ZUID, ZDATATYPE, ZDATA)
      SELECT 9, 1, uid, ZDATATYPE, ZDATA FROM android.ZETC;
    INSERT INTO ZTAG (Z_ENT, Z_OPT, ZUID, ZNAME, ZISDEL)
      SELECT 17, 1, uid, name, isDel FROM android.TAG;
    INSERT INTO ZBUDGET (Z_ENT, Z_OPT, ZUID, ZTARGETUID, ZDOTYPESTR, ZPERIODTYPEINT, ZISDEL)
      SELECT 3, 1, uid, targetUid, DO_TYPE, PERIOD_TYPE, IS_DEL FROM android.BUDGET;
    INSERT INTO ZBUDGETAMOUNT (Z_ENT, Z_OPT, ZUID, ZBUDGETUID, ZISDEL, ZAMOUNT)
      SELECT 4, 1, uid, budgetUid, IS_DEL, AMOUNT FROM android.BUDGET_AMOUNT;
    """
}
