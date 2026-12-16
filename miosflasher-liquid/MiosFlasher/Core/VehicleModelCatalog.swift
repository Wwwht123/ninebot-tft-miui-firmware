import Foundation

/// 车辆型号目录：用 SN 前 4 位匹配九号车型代号，与 Android 版保持一致。
enum VehicleModelCatalog {
    private static let models: [String: [String]] = [
        "2PDE": ["MzMIX 2025"],
        "2PDA": ["MzMAX 2025", "MMAX2 110P"],
        "0WDA": ["MzMIX 2024"],
        "2PDD": ["Mz110"],
        "2VDA": ["MMAX110 Mk2"],
        "1RDA": ["MMAX2 110P"],
        "1RDF": ["MMAX2 110P EVA"],
        "N4DE": ["Dz110P"],
        "N4DI": ["Dz110P Mk2"],
        "1PDB": ["Kz110"],
        "0KDK": ["F2z110 MAX"],
        "0MDA": ["Cz90"],
        "26DA": ["Fz1 60"],
        "36DC": ["Fz3 30"],
        "36DB": ["Fz3 110"],
        "3QDB": ["Fz5 110"],
        "4LDA": ["M5 / Mz3 30"],
        "4LDB": ["M5 / Mz3 30 闪骑"],
        "2HDC": ["N3 70c"]
    ]

    static func displayName(serial: String?) -> String? {
        guard let serial else { return nil }
        let normalized = serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard normalized.count >= 4 else { return nil }
        let key = String(normalized.prefix(4))
        guard let names = models[key], !names.isEmpty else { return nil }
        var unique: [String] = []
        for name in names where !unique.contains(name) { unique.append(name) }
        return unique.joined(separator: " / ")
    }

    static func looksLikeNinebotName(_ name: String?) -> Bool {
        guard let name, !name.isEmpty else { return false }
        let upper = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upper.hasPrefix("NB") || upper.hasPrefix("NINEBOT") || upper.hasPrefix("SEGWAY") {
            return true
        }
        return upper.count >= 4 && models[String(upper.prefix(4))] != nil
    }
}
