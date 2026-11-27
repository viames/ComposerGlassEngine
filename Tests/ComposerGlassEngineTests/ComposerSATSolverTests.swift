import Testing

@testable import ComposerGlassEngine

@Suite("Native Composer SAT solver")
struct ComposerSATSolverTests {
  @Test("Conflict learning agrees with exhaustive search for finite package graphs")
  func matchesExhaustiveAssignments() async throws {
    let packages = 6
    let mutexes = (0..<packages).map { [$0 * 2 + 1, $0 * 2 + 2] }
    let choices = mutexes.enumerated().map {
      ComposerSATChoice(issuer: nil, name: "package-\($0.offset)", candidates: $0.element)
    }
    var generator = GraphRandom()

    for seed in 0..<120 {
      let constraints = (0..<(8 + seed % 16)).map { _ in
        let variables = (0..<packages).shuffled(using: &generator).prefix(3)
        let literals = variables.enumerated().map { index, variable in
          let candidate = mutexes[variable][Int(generator.next() % 2)]
          return index == 0 ? -candidate : candidate
        }
        return ComposerSATClause(literals)
      }
      let clauses = mutexes.map { ComposerSATClause($0) } + constraints
      let coversAllClauses: (Set<Int>) -> Bool = { selected in
        clauses.allSatisfy { rule in
          rule.literals.contains { $0 > 0 ? selected.contains($0) : !selected.contains(-$0) }
        }
      }
      let satisfiable = (0..<(1 << packages)).contains { assignment in
        coversAllClauses(Set(mutexes.enumerated().map { index, versions in
          versions[(assignment >> index) & 1]
        }))
      }
      var solver = ComposerSATSolver(variableCount: packages * 2, clauses: clauses, mutexes: mutexes)
      switch try await solver.solve(choices: choices) {
      case .solution(let selected):
        #expect(satisfiable)
        #expect(selected.count == packages)
        #expect(coversAllClauses(selected))
      case .conflict:
        #expect(!satisfiable)
      }
    }
  }
}

private struct GraphRandom: RandomNumberGenerator {
  private var state: UInt64 = 20_261_127

  mutating func next() -> UInt64 {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return state
  }
}
