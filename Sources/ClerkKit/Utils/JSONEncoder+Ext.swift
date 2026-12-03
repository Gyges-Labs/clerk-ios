//
//  JSONEncoder+Ext.swift
//

import Foundation

extension JSONEncoder {
  static let clerkEncoder = makeClerkEncoder()
  static let sortedClerkEncoder = makeClerkEncoder(outputFormatting: .sortedKeys)

  private static func makeClerkEncoder(outputFormatting: OutputFormatting = []) -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.dateEncodingStrategy = .millisecondsSince1970
    encoder.outputFormatting = outputFormatting
    return encoder
  }
}
