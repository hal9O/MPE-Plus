//
//  Parameters.swift
//  MPEdrawExtension
//
//  Created by studio on 25/11/2026.
//

import Foundation
import AudioToolbox

/// Default values, also used by "double-click resets to default" in the UI.
enum MPEdrawDefaults {
    static let bendRange: AUValue = 48
}

let MPEdrawExtensionParameterSpecs = ParameterTreeSpec {
    ParameterGroupSpec(identifier: "global", name: "Global") {
        ParameterSpec(
            address: .bendRange,
            identifier: "bendRange",
            name: "Pitch Bend Range",
            units: .relativeSemiTones,
            valueRange: 1...96,
            defaultValue: MPEdrawDefaults.bendRange
        )
    }
}

extension ParameterSpec {
    init(
        address: MPEdrawExtensionParameterAddress,
        identifier: String,
        name: String,
        units: AudioUnitParameterUnit,
        valueRange: ClosedRange<AUValue>,
        defaultValue: AUValue,
        unitName: String? = nil,
        flags: AudioUnitParameterOptions = [AudioUnitParameterOptions.flag_IsWritable, AudioUnitParameterOptions.flag_IsReadable],
        valueStrings: [String]? = nil,
        dependentParameters: [NSNumber]? = nil
    ) {
        self.init(address: address.rawValue,
                  identifier: identifier,
                  name: name,
                  units: units,
                  valueRange: valueRange,
                  defaultValue: defaultValue,
                  unitName: unitName,
                  flags: flags,
                  valueStrings: valueStrings,
                  dependentParameters: dependentParameters)
    }
}
