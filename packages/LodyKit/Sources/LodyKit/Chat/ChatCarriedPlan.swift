enum ChatCarriedPlan {
  static func itemID(_ toolItemID: String) -> String { toolItemID + ":plan" }

  static func itemID(_ toolItemID: String, avoiding usedItemIDs: inout Set<String>) -> String {
    let base = toolItemID + ":plan"
    if usedItemIDs.insert(base).inserted {
      return base
    }
    var seq = 1
    while true {
      let candidate = "\(base)#\(seq)"
      if usedItemIDs.insert(candidate).inserted {
        return candidate
      }
      seq += 1
    }
  }
}
