import Foundation
import LedgerCore

/// How an iPhone Money Manager backup says what an Android one says
/// (docs/compatibility/money-manager-ios-schema-contract.md).
///
/// The iPhone app keeps the same entries, accounts and identifiers in a Core Data store: other
/// column names, amounts as binary64 instead of text, and dates counted in seconds from 2001.
/// Every reader looks a field up by its Android name and reads its literal through here, so the
/// two phones share one set of rules. The kept source fields and their provenance hold the
/// iPhone's own names and bytes.
public enum MoneyManagerIPhoneLayout {
  public static let profileID = "realbyte-ios-coredata-family"

  /// The tables an iPhone backup must have to be read as one.
  public static let requiredTables: Set<String> = [
    "Z_METADATA", "Z_PRIMARYKEY", "ZINOUTCOME", "ZASSET", "ZASSETGROUP", "ZCATEGORY", "ZCURRENCY",
  ]

  /// The iPhone columns the import reads, with their Android names. A column missing here is
  /// kept but never read.
  public static let androidColumns: [String: [String: String]] = [
    "ZINOUTCOME": [
      "ZUID": "uid", "ZASSETUID": "assetUid", "ZTOASSETUID": "toAssetUid",
      "ZCATEGORYUID": "ctgUid", "ZCURRENCYUID": "currencyUid", "ZDO_TYPE": "DO_TYPE",
      // The iPhone's own ZMONEY is empty on every row.
      "ZAMOUNT": "ZMONEY", "ZAMOUNTSUB": "IN_ZMONEY", "ZAMOUNTACCOUNT": "AMOUNT_ACCOUNT",
      "ZDATE": "ZDATE", "ZTXDATESTR": "WDATE", "ZCONTENT": "ZCONTENT", "ZMEMO": "ZDATA",
      "ZISDEL": "IS_DEL", "ZUTIME": "UTIME", "ZTXUIDTRANS": "txUidTrans",
      "ZTXUIDFEE": "txUidFee",
    ],
    "ZASSET": [
      "ZUID": "uid", "ZNICNAME": "NIC_NAME", "ZGROUPUID": "groupUid",
      "ZCURRENCYUID": "currencyUid", "ZCARDASSETUID": "cardAssetUid", "ZORDER": "ORDERSEQ",
      // Not ZZDATA and ZZDATA2: those hold what an Android phone said before the move, and the
      // iPhone doesn't update them.
      "ZISDEL": "ZDATA", "ZISREFLECT": "ZDATA2",
    ],
    "ZASSETGROUP": [
      "ZUID": "uid", "ZASSETGROUPNAME": "ACC_GROUP_NAME", "ZSTATUS": "TYPE",
      "ZORDER": "ORDERSEQ", "ZISDEL": "IS_DEL",
    ],
    "ZCATEGORY": [
      "ZUID": "uid", "ZNAME": "NAME", "ZPUID": "pUid", "ZORDER": "ORDERSEQ", "ZDOTYPE": "TYPE",
      "ZSTATUS": "STATUS", "ZISDEL": "C_IS_DEL",
    ],
    "ZCURRENCY": ["ZUID": "uid", "ZISO": "ISO"],
    "ZREPEATTRANSACTION": [
      "ZUID": "uid", "ZDOTYPE": "DO_TYPE", "ZREPEATTYPE": "REPEAT_TYPE",
      "ZNEXTDATE": "NEXT_DATE", "ZENDDATE": "END_DATE", "ZAMOUNTSUB": "AMOUNT_SUB",
      "ZASSETUID": "assetUid", "ZTOASSETUID": "toAssetUid", "ZCATEGORYUID": "ctgUid",
      "ZCURRENCYUID": "currencyUid", "ZISDEL": "IS_DEL", "ZPAYEE": "PAYEE",
    ],
  ]

  /// Without these columns an entry, account, category or currency can't be read.
  public static let requiredColumns: [String: [String]] = [
    "ZINOUTCOME": [
      "ZUID", "ZASSETUID", "ZCATEGORYUID", "ZCURRENCYUID", "ZDO_TYPE", "ZAMOUNT", "ZDATE",
      "ZTXDATESTR", "ZTXUIDTRANS", "ZISDEL",
    ],
    "ZASSET": ["ZUID", "ZGROUPUID", "ZCARDASSETUID"], "ZASSETGROUP": ["ZUID", "ZSTATUS"],
    "ZCATEGORY": ["ZUID"], "ZCURRENCY": ["ZUID", "ZISO"],
  ]

  static let amountColumns: Set<String> = ["ZAMOUNT", "ZAMOUNTSUB", "ZAMOUNTACCOUNT"]

  /// Milliseconds from 1970 to 2001, where Core Data counts from.
  static let referenceDateMilliseconds: Int64 = 978_307_200_000

  /// The Android name of an iPhone column. A column the import doesn't read gets a name no
  /// Android column has, so the iPhone's empty `ZMONEY` is never taken for an amount.
  static func column(_ column: String, table: String) -> String {
    androidColumns[table]?[column] ?? "iPhone." + column
  }

  static func literal(
    table: String, column: String, storageClass: CanonicalFieldStorageClass, payload: Data
  ) -> String? {
    if table == "ZINOUTCOME", amountColumns.contains(column), storageClass == .real {
      return MoneyManagerV19Semantics.binary64(payload).flatMap(decimalLiteral)
    }
    if table == "ZINOUTCOME", column == "ZDATE" {
      return epochMilliseconds(storageClass: storageClass, payload: payload).map(String.init)
    }
    return MoneyManagerV19Semantics.mappingLiteral(storageClass: storageClass, payload: payload)
  }

  /// The shortest decimal that is this number and no other: what the Android app writes for the
  /// same amount. Nil for a number that is no usable amount: not
  /// finite, 10^15 or more, or so small that it needs more than 20 places.
  public static func decimalLiteral(_ value: Double) -> String? {
    guard value.isFinite, abs(value) < 1e15 else { return nil }
    if value == 0 { return "0" }
    for places in 0...20 {
      let literal = String(format: "%.\(places)f", value)
      if Double(literal) == value { return literal }
    }
    return nil
  }

  /// `ZDATE` in milliseconds from 1970. Part of a millisecond is dropped, not rounded, so an
  /// entry never moves to the next day.
  static func epochMilliseconds(storageClass: CanonicalFieldStorageClass, payload: Data) -> Int64? {
    let since2001: Int64
    switch storageClass {
    case .integer:
      guard
        let seconds = MoneyManagerV19Semantics.mappingLiteral(
          storageClass: storageClass, payload: payload).flatMap(Int64.init),
        case let (milliseconds, overflow) = seconds.multipliedReportingOverflow(by: 1_000),
        !overflow
      else { return nil }
      since2001 = milliseconds
    case .real:
      guard let seconds = MoneyManagerV19Semantics.binary64(payload), abs(seconds) < 1e12 else {
        return nil
      }
      let milliseconds = seconds * 1_000
      let nearest = milliseconds.rounded()
      // A whole millisecond is rarely exact in binary64.
      since2001 = Int64(abs(milliseconds - nearest) < 0.001 ? nearest : milliseconds.rounded(.down))
    case .null, .text, .blob: return nil
    }
    let (result, overflow) = since2001.addingReportingOverflow(referenceDateMilliseconds)
    return overflow ? nil : result
  }
}

extension MoneyManagerV19Semantics {
  /// The name a source column is looked up by: its Android name, whichever phone wrote it.
  public static func column(_ column: String, table: String, profileID: String) -> String {
    profileID == MoneyManagerIPhoneLayout.profileID
      ? MoneyManagerIPhoneLayout.column(column, table: table) : column
  }

  /// A source field's literal, read the way the phone that wrote it means it.
  public static func mappingLiteral(
    profileID: String, table: String, column: String, storageClass: CanonicalFieldStorageClass,
    payload: Data
  ) -> String? {
    profileID == MoneyManagerIPhoneLayout.profileID
      ? MoneyManagerIPhoneLayout.literal(
        table: table, column: column, storageClass: storageClass, payload: payload)
      : mappingLiteral(storageClass: storageClass, payload: payload)
  }

  public static func mappingLiteral(
    profileID: String, table: String, column: String, storageClass: String, payload: Data
  ) -> String? {
    guard let storageClass = CanonicalFieldStorageClass(rawValue: storageClass) else { return nil }
    return mappingLiteral(
      profileID: profileID, table: table, column: column, storageClass: storageClass,
      payload: payload)
  }

  /// `aliases` and the iPhone columns that say the same, for picking columns out of a store.
  public static func sourceColumns(_ aliases: Set<String>) -> Set<String> {
    MoneyManagerIPhoneLayout.androidColumns.values.reduce(into: aliases) { names, columns in
      for (iPhone, android) in columns where aliases.contains(android) { names.insert(iPhone) }
    }
  }

  static func binary64(_ payload: Data) -> Double? {
    guard payload.count == 8 else { return nil }
    return Double(bitPattern: payload.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
  }
}
