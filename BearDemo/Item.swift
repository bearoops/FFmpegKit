//
//  Item.swift
//  BearDemo
//
//  Created by issuser on 2026/12/22.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    
    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}
