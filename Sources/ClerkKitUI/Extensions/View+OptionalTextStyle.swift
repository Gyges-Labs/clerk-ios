//
//  View+OptionalTextStyle.swift
//  Clerk
//

#if os(iOS) || os(macOS)

import SwiftUI

extension View {
  /// `fontWeight(nil)` clears a weight set further up the view tree, so a `nil` weight
  /// applies no modifier at all.
  @ViewBuilder
  func fontWeight(ifSet weight: Font.Weight?) -> some View {
    if let weight {
      fontWeight(weight)
    } else {
      self
    }
  }

  /// `underline(false)` clears an underline set further up the view tree, so an inactive
  /// underline applies no modifier at all.
  @ViewBuilder
  func underline(ifActive isActive: Bool) -> some View {
    if isActive {
      underline()
    } else {
      self
    }
  }
}

#endif
