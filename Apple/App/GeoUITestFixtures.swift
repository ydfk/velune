#if DEBUG && targetEnvironment(simulator)
import Foundation

// 只供隔离模拟器的真实编译/缓存验收使用，不进入 Release。
enum GeoUITestFixtures {
    static func data(name: String) throws -> Data {
        let encoded: [String: String] = [
            "asn": "AAARAAABAAAAAAAAAAAAAAAAAAAAAOJYYXV0b25vbW91c19zeXN0ZW1fbnVtYmVyAgL8AF0BYXV0b25vbW91c19zeXN0ZW1fb3JnYW5pemF0aW9uSXN5bnRoZXRpY6vN701heE1pbmQuY29t6VtiaW5hcnlfZm9ybWF0X21ham9yX3ZlcnNpb24BAgJbYmluYXJ5X2Zvcm1hdF9taW5vcl92ZXJzaW9uAAJLYnVpbGRfZXBvY2gBAgFNZGF0YWJhc2VfdHlwZUxHZW9MaXRlMi1BU05LZGVzY3JpcHRpb27hQmVuSXN5bnRoZXRpY0ppcF92ZXJzaW9uAQIGSWxhbmd1YWdlcwEEQmVuSm5vZGVfY291bnQBAgFLcmVjb3JkX3NpemUBAhg=",
            "geoip": "CkUKAkNOEggKBH8AAAAQCBIICgTAAAIAEBgSFQoQAAAAAAAAAAAAAAAAAAAAARCAARIUChAgAQ24AAAAAAAAAAAAAAAAECA=",
            "geosite": "CloKAkNOEg8IAhILdmVsdW5lLnRlc3QSFggDEhJleGFjdC5leGFtcGxlLnRlc3QSCRIHa2V5d29yZBIgCAESE15yZWdleFswLTldK1wudGVzdCQaBwoDYWRzEAE=",
            "mmdb": "AAARAAABAAAAAAAAAAAAAAAAAAAAAEJjbqvN701heE1pbmQuY29t6VtiaW5hcnlfZm9ybWF0X21ham9yX3ZlcnNpb24BAgJbYmluYXJ5X2Zvcm1hdF9taW5vcl92ZXJzaW9uAAJLYnVpbGRfZXBvY2gBAgFNZGF0YWJhc2VfdHlwZUtNZXRhLWdlb2lwMEtkZXNjcmlwdGlvbuFCZW5Jc3ludGhldGljSmlwX3ZlcnNpb24BAgZJbGFuZ3VhZ2VzAQRCZW5Kbm9kZV9jb3VudAECAUtyZWNvcmRfc2l6ZQECGA==",
        ]
        guard let value = encoded[name], let data = Data(base64Encoded: value) else { throw ResourcePreparationError.invalidResource }
        return data
    }
}
#endif
