import Foundation

/// Body-composition formulas for the OKOK C0 family.
///
/// Direct port of `OkOkV2Lib` (openScale Android, `core/bluetooth/libs/OkOkV2Lib.kt`),
/// itself based on reverse-engineering of the vendor app
/// (https://github.com/Alchives/reverse-engineering/tree/okok-c0).
/// Arithmetic is kept in `Float` with the same operation order so results
/// reproduce the Android values bit-for-bit (up to libm `pow` differences,
/// avoided here by using integer powers).
public struct OkOkV2Lib {
    public var age: Int
    /// 1 = male, 0 = female (vendor convention).
    public var sex: Int
    /// Body height in cm.
    public var height: Float

    public init(age: Int, sex: Int, height: Float) {
        self.age = age
        self.sex = sex
        self.height = height
    }

    private static let male = 1

    public func getLBM(weight: Float, impedance: Float) -> Float {
        weight - getFatMass(weight: weight, impedance: impedance)
    }

    public func getMuscle(weight: Float, impedance: Float) -> Float {
        let smm = ((height * 0.2573) + (weight * 0.1745) - (Float(age) * 0.0161)
            + (Float(sex) * 2.4269) - (impedance * 0.017) - 20.2165)
            .clamped(20, 70)
        return smm * 100 / weight
    }

    private func getMuscleMass(weight: Float, impedance: Float) -> Float {
        let bodyFat = getBodyFat(weight: weight, impedance: impedance)

        if bodyFat > 45 {
            return (weight - (weight * 0.05)) - 4
        } else if bodyFat < 5 {
            return (weight - (weight * 0.05)) - 1
        }

        let raw: Float
        if sex == Self.male {
            raw = (height * 0.2867) + (weight * 0.3894) - (Float(age) * 0.0408)
                - (impedance * 0.01235) - 15.7665
        } else {
            raw = (height * 0.3186) + (weight * 0.1934) - (Float(age) * 0.0206)
                - (impedance * 0.0132) - 16.4556
        }
        return raw.clamped(20, 70)
    }

    public func getWater(weight: Float, impedance: Float) -> Float {
        if age <= 17 { return 0 }

        let kg: Float
        if sex == Self.male {
            kg = (height * 0.0939) + (weight * 0.3758) - (Float(age) * 0.0032)
                - (impedance * 6.925E-3) + 0.097
        } else {
            kg = (height * 0.0877) + (weight * 0.2973) - (Float(age) * 0.0128)
                - (impedance * 0.00603) + 0.5175
        }

        return (kg / weight * 100).clamped(20, 85)
    }

    public func getWaterMass(weight: Float, impedance: Float) -> Float {
        if age <= 17 { return 0 }
        return (getWater(weight: weight, impedance: impedance) / 100) * weight
    }

    public func getBoneMass(weight: Float, impedance: Float) -> Float {
        let fm = weight - getFatMass(weight: weight, impedance: impedance)
            - getMuscleMass(weight: weight, impedance: impedance)
        return fm.clamped(1, 4)
    }

    public func getVisceralFat(weight: Float, impedance: Float) -> Float {
        if age <= 17 { return 0 }
        let f: Float
        if sex == Self.male {
            f = (height * -0.2675) + (weight * 0.42) + (Float(age) * 0.1462)
                + (impedance * 0.0123) + 13.9871
        } else {
            f = (height * -0.1651) + (weight * 0.2628) + (Float(age) * 0.0649)
                + (impedance * 0.0024) + 12.3445
        }
        return f.clamped(1, 60)
    }

    private func getFatMass(weight: Float, impedance: Float) -> Float {
        if sex == Self.male {
            (height * -0.3315) + (weight * 0.6216) + (Float(age) * 0.0183)
                + (impedance * 0.0085) + 22.554
        } else {
            (height * -0.3332) + (weight * 0.7509) + (Float(age) * 0.0196)
                + (impedance * 0.0072) + 22.7193
        }
    }

    public func getBodyFat(weight: Float, impedance: Float) -> Float {
        (getFatMass(weight: weight, impedance: impedance) / weight * 100).clamped(5, 45)
    }

    public func getBMR(weight: Float) -> Float {
        if sex == Self.male {
            66 + (weight * 13.7) + (height * 5) - (Float(age) * 6.8)
        } else {
            655 + (weight * 9.6) + (height * 1.8) - (Float(age) * 4.7)
        }
    }

    public func getProtein(weight: Float, impedance: Float) -> Float {
        if age <= 17 { return 0 }
        return (getMuscleMass(weight: weight, impedance: impedance)
            - getWaterMass(weight: weight, impedance: impedance)) / weight * 100
    }

    // Copied from original implementation
    // I don't know what the heck this formula supposed to calculate
    public func getScore(weight: Float, impedance: Float) -> Float {
        if age <= 17 { return 0 }

        let bodyFat = getBodyFat(weight: weight, impedance: impedance)
        let muscleMass = getMuscleMass(weight: weight, impedance: impedance)
        let viscera = getVisceralFat(weight: weight, impedance: impedance)

        let var1 = (((weight / (height * height)) * 10000).let {
            (((($0 * $0) * -5.686) + ($0 * 241.7)) - 2470).clamped(55, 96)
        }) * (viscera == 0 ? 0.48 : 0.4)

        let var2: Float
        let var3: Float
        let i = bodyFat + (Float(age) * 0.03)
        if sex == Self.male {
            var2 = min(
                55,
                0.4248 + (i * 10.85) - (powInt(i, 2) * 0.2952) - (powInt(i, 3) * 3.181E-3) + (powInt(i, 4) * 1.085E-4)
            )
            var3 = max(muscleMass + 90 - (weight * 0.77), 100)
        } else {
            var2 = min(
                55,
                80.42 - (i * 10.02) + (powInt(i, 2) * 0.9597) - (powInt(i, 3) * 3.181E-3) + (powInt(i, 4) * 2.469E-4)
            )
            var3 = max(muscleMass + 90 - (weight * 0.735), 100)
        }

        let var4: Float
        if viscera == 0 {
            var4 = 0
        } else if viscera >= 15 {
            var4 = -4
        } else {
            var4 = min(
                -50,
                89.35 + (viscera * 30.38) + (powInt(viscera, 2) * -22.27)
                    + (powInt(viscera, 3) * 3.912) + (powInt(viscera, 4) * -0.2825)
                    + (powInt(viscera, 5) * 7.212E-3)
            ) * 0.08
        }

        let score = var1 + (0.4 * var2) + (0.1 * var3) + var4
        return score.clamped(45, 100)
    }

    public func getBodyAge(weight: Float, impedance: Float) -> Int {
        if age <= 17 { return 0 }

        let bodyAge: Float
        if sex == Self.male {
            bodyAge = (height * -0.7471) + (weight * 0.9161) + (Float(age) * 0.4184)
                + (impedance * 0.0517) + 54.2267
        } else {
            bodyAge = (height * -1.1165) + (weight * 1.5784) + (Float(age) * 0.4615)
                + (impedance * 0.0415) + 83.2548
        }
        // The vendor's own clamp reads min(18, max(age, 80)), which can only ever return 18.
        // The value was never published, so the slip stayed invisible; keep the intended
        // 18..80 window now that it is.
        return Int(bodyAge).clamped(18, 80)
    }

    private func getIdealWeight() -> Float {
        if sex == Self.male { 0.7 * (height - 80) } else { height - 70 }
    }

    public func getObesity(weight: Float) -> Float {
        let ideal = getIdealWeight()
        if ideal == 0 { return 0 }
        return (weight - ideal) / ideal * 100
    }

    public func getBodyFatObesity(weight: Float) -> Float {
        let ideal = getIdealWeight()
        return (weight - ideal) / ideal * 100
    }

    public func getProteinObesity(weight: Float, impedance: Float) -> Float {
        100 - getBodyFat(weight: weight, impedance: impedance)
            - getWater(weight: weight, impedance: impedance) - ((sex == Self.male ? 300 : 250) / weight)
    }

    // MARK: - Helpers

    /// Integer power by repeated multiplication, matching Kotlin's `Float.pow(Int)`
    /// for the small exponents used here without depending on libm `powf`.
    private func powInt(_ base: Float, _ exponent: Int) -> Float {
        var result: Float = 1
        for _ in 0..<exponent { result *= base }
        return result
    }
}

private extension Float {
    func clamped(_ lower: Float, _ upper: Float) -> Float {
        min(upper, max(lower, self))
    }
}

private extension Int {
    func clamped(_ lower: Int, _ upper: Int) -> Int {
        Swift.min(upper, Swift.max(lower, self))
    }
}

private extension Float {
    func `let`<T>(_ transform: (Float) -> T) -> T { transform(self) }
}
