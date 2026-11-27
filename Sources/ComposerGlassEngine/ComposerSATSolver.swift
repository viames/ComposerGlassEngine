import Foundation

/// Signed integer literals refer to package candidates, starting at one.
/// A clause is a disjunction; a mutex is a group with at most one true member.
struct ComposerSATClause: Sendable {
  let literals: [Int]
  let problem: ComposerResolutionProblem?

  init(_ literals: [Int], problem: ComposerResolutionProblem? = nil) {
    self.literals = literals
    self.problem = problem
  }
}

struct ComposerSATChoice: Sendable {
  /// Package that activates this requirement. Root requirements have no issuer.
  let issuer: Int?
  let name: String
  let candidates: [Int]
}

enum ComposerSATEvent: Sendable {
  case selected(name: String, candidates: Int, id: Int)
  case reverted(name: String, id: Int)
}

enum ComposerSATResult: Sendable {
  case solution(Set<Int>)
  case conflict(ComposerResolutionProblem?)
}

/// Watched-literal propagation, conflict learning and nonchronological backtracking.
/// Decision order is supplied by the package rule builder, independently of SAT.
struct ComposerSATSolver {
  private enum Reason {
    case clause(Int)
    case mutex(Int, Int)
  }

  private struct Clause {
    let rule: ComposerSATClause
    var first = 0
    var second = 1
  }

  private struct Decision {
    let name: String
    let literal: Int
    let trailStart: Int
    let alternatives: [Int]
  }

  private var rules: [Clause] = []
  private var watches: [[Int]]
  private var mutexes: [[Int]]
  private var groupsByVariable: [[Int]]
  private var values: [Int8]
  private var levels: [Int]
  private var reasons: [Reason?]
  private var trail: [Int] = []
  private var propagationIndex = 0
  private var decisions: [Decision] = []
  private var assertions: [Int] = []
  private var emptyClause: Int?

  init(variableCount: Int, clauses: [ComposerSATClause], mutexes: [[Int]]) {
    let count = variableCount + 1
    self.watches = Array(repeating: [], count: count * 2)
    self.values = Array(repeating: 0, count: count)
    self.levels = Array(repeating: 0, count: count)
    self.reasons = Array(repeating: nil, count: count)
    self.groupsByVariable = Array(repeating: [], count: count)
    self.mutexes = mutexes
    for (index, group) in mutexes.enumerated() {
      for variable in group { groupsByVariable[variable].append(index) }
    }
    for clause in clauses { _ = add(clause) }
  }

  mutating func solve(
    choices: [ComposerSATChoice],
    prefer: (String, [Int]) -> [Int] = { _, candidates in candidates },
    progress: (@Sendable (ComposerSATEvent) async -> Void)? = nil
  ) async throws -> ComposerSATResult {
    try Task.checkCancellation()
    if let emptyClause { return .conflict(rules[emptyClause].rule.problem) }
    for index in assertions {
      let literal = rules[index].rule.literals[0]
      if !assign(literal, reason: .clause(index)) {
        return .conflict(explanation(for: .clause(index)))
      }
    }
    if let conflict = try propagate() { return .conflict(explanation(for: conflict)) }
    var reported = Set<Int>()
    for choice in choices where choice.issuer == nil && choice.candidates.count == 1 {
      let id = choice.candidates[0]
      if reported.insert(id).inserted && values[id] == 1 {
        await progress?(.selected(name: choice.name, candidates: 1, id: id))
      }
    }

    while true {
      try Task.checkCancellation()
      if let conflict = try propagate() {
        let problem = explanation(for: conflict)
        if decisions.isEmpty { return .conflict(problem) }
        let learned = learn(from: conflict)
        let reverted = backtrack(to: learned.level)
        for decision in reverted.reversed() {
          await progress?(.reverted(name: decision.name, id: decision.literal))
        }
        let rule = add(ComposerSATClause(learned.literals, problem: problem))
        if !assign(learned.literals[0], reason: .clause(rule)) {
          return .conflict(problem)
        }
        continue
      }

      if let (choice, candidates) = nextDecision(choices) {
        let preferred = prefer(choice.name, candidates)
        let literal = preferred[0]
        decide(literal, name: choice.name, alternatives: Array(preferred.dropFirst()))
        await progress?(.selected(name: choice.name, candidates: candidates.count, id: literal))
        continue
      }
      // When a later decision already selected another provider for an earlier
      // requirement, revisit that branch to avoid keeping the redundant provider.
      guard let (level, alternative) = redundantDecision() else {
        return .solution(Set(trail.filter { $0 > 0 }))
      }
      let name = decisions[level].name
      let reverted = backtrack(to: level)
      for decision in reverted.reversed() {
        await progress?(.reverted(name: decision.name, id: decision.literal))
      }
      decide(alternative, name: name, alternatives: [])
      await progress?(.selected(name: name, candidates: 1, id: alternative))
    }
  }

  private mutating func decide(_ literal: Int, name: String, alternatives: [Int]) {
    decisions.append(Decision(name: name, literal: literal, trailStart: trail.count, alternatives: alternatives))
    _ = assign(literal, reason: nil)
  }

  private func redundantDecision() -> (Int, Int)? {
    for level in decisions.indices.reversed() {
      if let alternative = decisions[level].alternatives.first(where: { values[$0] == 1 && levels[$0] > level + 1 }) {
        return (level, alternative)
      }
    }
    return nil
  }

  private func nextDecision(_ choices: [ComposerSATChoice]) -> (ComposerSATChoice, [Int])? {
    for choice in choices {
      if let issuer = choice.issuer, values[issuer] != 1 { continue }
      if choice.candidates.contains(where: { values[$0] == 1 }) { continue }
      let remaining = choice.candidates.filter { values[$0] == 0 }
      if !remaining.isEmpty { return (choice, remaining) }
    }
    return nil
  }

  private mutating func add(_ rule: ComposerSATClause) -> Int {
    let index = rules.count
    rules.append(Clause(rule: rule))
    switch rule.literals.count {
    case 0:
      if emptyClause == nil { emptyClause = index }
    case 1:
      assertions.append(index)
    default:
      watches[Self.watchIndex(rule.literals[0])].append(index)
      watches[Self.watchIndex(rule.literals[1])].append(index)
    }
    return index
  }

  private static func watchIndex(_ literal: Int) -> Int {
    abs(literal) * 2 + (literal < 0 ? 1 : 0)
  }

  private func value(_ literal: Int) -> Int8 {
    literal > 0 ? values[literal] : -values[-literal]
  }

  private mutating func assign(_ literal: Int, reason: Reason?) -> Bool {
    let variable = abs(literal)
    if values[variable] != 0 { return value(literal) == 1 }
    values[variable] = literal > 0 ? 1 : -1
    levels[variable] = decisions.count
    reasons[variable] = reason
    trail.append(literal)
    return true
  }

  private mutating func propagate() throws -> Reason? {
    while propagationIndex < trail.count {
      if propagationIndex.isMultiple(of: 64) { try Task.checkCancellation() }
      let literal = trail[propagationIndex]
      propagationIndex += 1
      if literal > 0 {
        for group in groupsByVariable[literal] {
          for other in mutexes[group] where other != literal {
            let reason = Reason.mutex(literal, other)
            if !assign(-other, reason: reason) { return reason }
          }
        }
      }

      let falseLiteral = -literal
      let bucket = Self.watchIndex(falseLiteral)
      let watching = watches[bucket]
      watches[bucket].removeAll(keepingCapacity: true)
      for (offset, index) in watching.enumerated() {
        let rule = rules[index]
        let literals = rule.rule.literals
        let firstIsFalse = literals[rule.first] == falseLiteral
        let otherIndex = firstIsFalse ? rule.second : rule.first
        let other = literals[otherIndex]
        if value(other) != 1, let replacement = literals.indices.first(where: {
          $0 != rule.first && $0 != rule.second && value(literals[$0]) != -1
        }) {
          if firstIsFalse { rules[index].first = replacement }
          else { rules[index].second = replacement }
          watches[Self.watchIndex(literals[replacement])].append(index)
          continue
        }
        watches[bucket].append(index)
        let reason = Reason.clause(index)
        if !assign(other, reason: reason) {
          watches[bucket].append(contentsOf: watching.dropFirst(offset + 1))
          return reason
        }
      }
    }
    return nil
  }

  private func literals(for reason: Reason) -> [Int] {
    switch reason {
    case .clause(let index): rules[index].rule.literals
    case .mutex(let left, let right): [-left, -right]
    }
  }

  private func explanation(for conflict: Reason) -> ComposerResolutionProblem? {
    var pending = [conflict]
    var seen = Set<Int>()
    var best: ComposerResolutionProblem?
    while let reason = pending.popLast() {
      if case .clause(let index) = reason, let problem = rules[index].rule.problem,
        best == nil || Self.priority(problem) > Self.priority(best!)
      {
        best = problem
      }
      for literal in literals(for: reason) where value(literal) == -1 {
        let variable = abs(literal)
        if seen.insert(variable).inserted, let cause = reasons[variable] {
          pending.append(cause)
        }
      }
    }
    return best
  }

  private static func priority(_ problem: ComposerResolutionProblem) -> Int {
    switch problem.reason {
    case .blockedByPolicy: 4
    case .platformPackageUnavailable, .platformVersionMismatch: 3
    case .packageConflict, .invalidConstraint: 2
    case .packageNotFound: 1
    case .noCompatibleVersion: 0
    }
  }

  /// Resolve the conflict with assignment reasons until just one literal at
  /// the current decision level remains. That literal becomes forced after the jump.
  private func learn(from conflict: Reason) -> (literals: [Int], level: Int) {
    let current = decisions.count
    var seen = Set<Int>()
    var antecedent = literals(for: conflict)
    var learned: [Int] = []
    var unresolved = 0
    var cursor = trail.count
    var pivot = 0
    repeat {
      for literal in antecedent {
        let variable = abs(literal)
        guard variable != abs(pivot), levels[variable] > 0,
          seen.insert(variable).inserted
        else { continue }
        if levels[variable] == current { unresolved += 1 }
        else { learned.append(literal) }
      }
      repeat {
        cursor -= 1
        pivot = trail[cursor]
      } while !seen.contains(abs(pivot))
      unresolved -= 1
      if unresolved > 0 {
        antecedent = reasons[abs(pivot)].map { literals(for: $0) } ?? []
      }
    } while unresolved > 0

    learned.sort {
      let left = levels[abs($0)]
      let right = levels[abs($1)]
      return left == right ? $0 < $1 : left > right
    }
    return ([-pivot] + learned, learned.first.map { levels[abs($0)] } ?? 0)
  }

  private mutating func backtrack(to level: Int) -> [Decision] {
    let start = decisions[level].trailStart
    let reverted = Array(decisions[level...])
    decisions.removeLast(decisions.count - level)
    for literal in trail[start...] {
      let variable = abs(literal)
      values[variable] = 0
      levels[variable] = 0
      reasons[variable] = nil
    }
    trail.removeLast(trail.count - start)
    propagationIndex = min(propagationIndex, start)
    return reverted
  }
}
