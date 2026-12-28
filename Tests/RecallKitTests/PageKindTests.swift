import Foundation
import RecallCore
import RecallEmbeddings
import Testing

@testable import RecallKit

private let modelsFolder = ProcessInfo.processInfo.environment["RECALL_MODELS_DIR"] ?? ""
private let runsLive =
    ProcessInfo.processInfo.environment["RECALL_LIVE_EMBEDDINGS"] == "1" && !modelsFolder.isEmpty

private struct Topic {
    let name: String
    let version: String
    let site: String
    let sentence: String
    let question: String

    init(
        _ name: String,
        _ version: String,
        _ site: String,
        _ sentence: String,
        _ question: String
    ) {
        self.name = name
        self.version = version
        self.site = site
        self.sentence = sentence
        self.question = question
    }
}

private enum Kind: String, CaseIterable {
    case long = "A"
    case inventedName = "B"
    case siteName = "C"
    case noName = "D"
    case inventedNameWithoutHeader = "E"
    case siteNameWithoutHeader = "F"
}

private let lines = [
    "The team meets again on Thursday.",
    "Please add your notes below this list.",
    "Nothing else changed since last week.",
    "The next review is planned for spring.",
    "Two people asked for a printed copy.",
    "Shipping takes about four days.",
    "The old manual stays online until summer.",
    "Questions go to the front desk.",
]

private let topics = [
    Topic("Monfervor", "7.21.6", "Fountain Journal", "keeps the garden gate from squeaking", "What stops the noisy door outside?"),
    Topic("Lodtordal", "7.45.8", "Market Street", "dries wet hiking boots overnight", "How do I get soaked shoes ready by morning?"),
    Topic("Brabradal", "9.41.2", "Blue Harbor", "sorts family photos by the year they were taken", "What puts old pictures in order of time?"),
    Topic("Lodmontik", "5.11.4", "Oak Valley", "warns when the freezer door stays open", "What tells me the ice box isn't shut?"),
    Topic("Kespalmex", "7.41.3", "Borough Gazette", "waters the tomatoes while nobody is home", "What looks after vegetables during a trip?"),
    Topic("Fervelvor", "4.36.3", "Northern Star", "reads bedtime stories to small children", "What tells tales to kids at night?"),
    Topic("Loddrinix", "9.31.9", "Copper Lane", "finds the cheapest train to the coast", "How do I travel to the sea for little money?"),
    Topic("Monfernix", "3.18.2", "Maple Square", "cleans coffee stains from white shirts", "What removes brown spots from clothes?"),
    Topic("Monpalmex", "6.14.6", "Cedar Creek", "counts the birds that visit the balcony", "What keeps track of feathered guests?"),
    Topic("Ferveltik", "2.43.5", "Union Station", "tunes an old piano in ten minutes", "What gets a keyboard instrument in key?"),
    Topic("Torkestik", "7.36.8", "Liberty Hall", "folds paper boats without any help", "What makes little ships from sheets?"),
    Topic("Keskesdal", "8.36.4", "Pine Ridge", "charges bicycle lamps from sunlight", "What powers bike lights with solar energy?"),
    Topic("Monbradal", "8.40.4", "Broad Avenue", "shows which bridge is closed for repairs", "How do I learn that a river crossing is shut?"),
    Topic("Ferpalnix", "7.36.9", "Sunset Corner", "mixes paint to match a faded wall", "What gets the right color for an old room?"),
    Topic("Drizunnix", "4.17.9", "Eastern Post", "wakes heavy sleepers with the smell of toast", "What gets people out of bed using food?"),
    Topic("Drifernix", "6.45.6", "Capital Weekly", "measures how much snow is on the roof", "What checks the winter load on a house?"),
    Topic("Torveltik", "5.37.8", "Village Green", "teaches parrots to say good morning", "What trains talking birds to greet people?"),
    Topic("Palpaldal", "2.28.3", "Liberty Tribune", "repairs cracked phone screens with glue", "What fixes broken glass on a mobile?"),
    Topic("Kestormex", "2.36.6", "Mill Pond", "plans a menu from leftovers in the fridge", "What cooks with food that's still there?"),
    Topic("Torloddal", "4.11.3", "Quarry Hill", "hides cables behind the bookshelf", "What makes wires at home invisible?"),
    Topic("Lodbravor", "9.32.8", "Flint Hollow", "translates road signs while driving abroad", "What explains traffic boards in other countries?"),
    Topic("Montormex", "3.40.5", "Clover Field", "cuts hedges into the shape of animals", "What trims bushes to look like creatures?"),
    Topic("Lodpalmex", "6.29.2", "Western Herald", "polishes silver spoons in one minute", "What makes shiny cutlery fast?"),
    Topic("Braveltik", "3.40.7", "Central Bulletin", "tells campers when a storm is near", "What warns people in tents about bad weather?"),
    Topic("Ferkesvor", "8.41.9", "Beacon Point", "keeps bread fresh for nine days", "How does a loaf stay soft for over a week?"),
    Topic("Vellodtik", "7.18.7", "Meadow Lane", "maps every bench in the city park", "Where can I look up places to sit outdoors?"),
    Topic("Dribratik", "2.18.5", "Granite Falls", "turns old jeans into sturdy bags", "What reuses worn trousers to carry things?"),
    Topic("Monlodbun", "2.24.8", "Willow Bend", "answers the door when hands are full", "What opens for me while I hold shopping?"),
    Topic("Vellodbun", "9.31.6", "Orchard Row", "grinds coffee beans before sunrise", "What prepares a hot morning drink early?"),
    Topic("Drikestik", "5.26.3", "Prairie Times", "paints tiny portraits on eggshells", "What makes small pictures of faces?"),
    Topic("Velmonmex", "5.38.4", "Canyon View", "lifts heavy boxes up the stairs", "What carries weight between floors?"),
    Topic("Lodzunbun", "9.38.8", "Harvest Moon", "writes thank-you letters to grandparents", "What sends gratitude to elderly relatives?"),
    Topic("Palpalbun", "3.41.8", "Temple Court", "catches mice without hurting them", "How do I get rid of rodents gently?"),
    Topic("Drizundal", "6.28.7", "Chestnut Grove", "explains board games to beginners", "What teaches unskilled players the rules?"),
    Topic("Monlodtik", "4.15.4", "Falcon Ridge", "stops babies from crying on planes", "What calms infants during a flight?"),
    Topic("Monkestik", "9.28.5", "Autumn Leaf", "finds lost keys under the sofa", "What locates missing things below furniture?"),
    Topic("Bradrivor", "7.25.7", "Highland Echo", "builds sandcastles with four towers", "What makes forts at the beach?"),
    Topic("Kesbramex", "2.15.9", "Juniper Way", "bakes gluten-free pizza in a pan", "What cooks Italian food without wheat?"),
    Topic("Torpaldal", "5.38.2", "Anchor Bay", "measures the depth of a lake", "How do I learn how far down the water goes?"),
    Topic("Torvelvor", "2.45.2", "Crescent Hill", "reminds drivers to check their tires", "What tells motorists to look at the wheels?"),
]

private func page(_ index: Int, _ kind: Kind) -> Moment {
    let topic = topics[index]
    let title: String
    var text: [String]
    switch kind {
    case .long:
        let around = (0..<6).map { lines[(index + $0) % lines.count] }
        title = "\(topic.name) notes"
        text = ["Release notes for \(topic.name)"]
        text.append(contentsOf: around.prefix(3))
        text.append("\(topic.name) \(topic.version) \(topic.sentence).")
        text.append(contentsOf: around.suffix(3))
    case .inventedName, .inventedNameWithoutHeader:
        title = "\(topic.name) notes"
        text = [
            "Release notes for \(topic.name)",
            "\(topic.name) \(topic.version) \(topic.sentence).",
        ]
    case .siteName, .siteNameWithoutHeader:
        title = topic.site
        text = [topic.site, "It \(topic.sentence)."]
    case .noName:
        title = "Notes"
        text = ["Notes", "It \(topic.sentence)."]
    }
    return Moment(
        timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
        appName: "Pages",
        bundleID: "test.example.pages",
        windowTitle: title,
        text: text.joined(separator: "\n"),
        source: .accessibility
    )
}

private func pieces(_ index: Int, _ kind: Kind, maxCharacters: Int) -> [String] {
    let moment = page(index, kind)
    let chunks = EmbeddingText.chunks(of: moment, maxCharacters: maxCharacters)
    guard kind == .inventedNameWithoutHeader || kind == .siteNameWithoutHeader else {
        return chunks
    }
    let header = "\(moment.appName) | \(moment.windowTitle)\n"
    return chunks.map { $0.hasPrefix(header) ? String($0.dropFirst(header.count)) : $0 }
}

private func similarity(_ left: [Float], _ right: [Float]) -> Float {
    zip(left, right).reduce(Float(0)) { $0 + $1.0 * $1.1 }
}

@available(macOS 15.0, *)
@Test(.enabled(if: runsLive), arguments: [EmbeddingModel.potionBase8M, .bgeSmallEnglish])
func whereEachKindOfPageRanks(model: EmbeddingModel) async throws {
    let folder = ModelFolder(root: URL(fileURLWithPath: modelsFolder))
    let engine = HuggingFaceEmbeddingEngine(model: model, folder: folder)
    let tag = model == .bgeSmallEnglish ? "bge" : "potion"
    #expect(topics.count == 40)
    print("PAGEKIND MODEL \(tag) \(model.repository)@\(model.revision)")

    var pages: [Kind: [[[Float]]]] = [:]
    for kind in Kind.allCases {
        var vectors: [[[Float]]] = []
        var inTwo = 0
        for index in topics.indices {
            let chunks = pieces(index, kind, maxCharacters: engine.maxCharacters)
            if index == 0 {
                print("PAGEKIND TEXT \(tag) \(kind.rawValue)", chunks)
            }
            #expect(kind == .long ? (1...2).contains(chunks.count) : chunks.count == 1)
            if chunks.count == 2 { inTwo += 1 }
            vectors.append(try await engine.embed(chunks, as: .document))
        }
        pages[kind] = vectors
        print("PAGEKIND PIECES \(tag) \(kind.rawValue) in two pieces \(inTwo) of \(topics.count)")
    }
    let questions = try await engine.embed(topics.map(\.question), as: .query)
    #expect(questions.count == topics.count)
    let length = questions.first?.count ?? 0
    #expect(length == model.dimensions)
    let label = "\(model.repository)@\(model.revision) length \(length)"

    var firstFive: [Kind: Int] = [:]
    var firstTwenty: [Kind: Int] = [:]
    var ownFive: [Kind: Int] = [:]
    var ownTwenty: [Kind: Int] = [:]
    let long = try #require(pages[.long])
    for index in topics.indices {
        let question = questions[index]
        func best(_ vectors: [[Float]]) -> Float {
            vectors.map { similarity($0, question) }.max() ?? -1
        }
        let crowd = topics.indices.filter { $0 != index }.map { best(long[$0]) }
        var row = "PAGEKIND PLACE \(tag) \(index)"
        var ownRow = "PAGEKIND OWN \(tag) \(index)"
        for kind in Kind.allCases {
            let mine = try #require(pages[kind])
            let own = best(mine[index])
            let place = 1 + crowd.count { $0 >= own }
            if place <= 5 { firstFive[kind, default: 0] += 1 }
            if place <= 20 { firstTwenty[kind, default: 0] += 1 }
            row += " \(kind.rawValue)=\(place)/\(String(format: "%.3f", own))"
            let sameKind = topics.indices.filter { $0 != index }.map { best(mine[$0]) }
            let ownPlace = 1 + sameKind.count { $0 >= own }
            if ownPlace <= 5 { ownFive[kind, default: 0] += 1 }
            if ownPlace <= 20 { ownTwenty[kind, default: 0] += 1 }
            ownRow += " \(kind.rawValue)=\(ownPlace)"
        }
        print(ownRow)
        print(row, "crowd best", String(format: "%.3f", crowd.max() ?? -1))
    }
    for kind in Kind.allCases {
        print(
            "PAGEKIND TOTAL \(tag) \(kind.rawValue) first five \(firstFive[kind, default: 0])",
            "first twenty \(firstTwenty[kind, default: 0]) of \(topics.count)",
            "model \(label)"
        )
    }
    for kind in Kind.allCases {
        print(
            "PAGEKIND OWNTOTAL \(tag) \(kind.rawValue) first five \(ownFive[kind, default: 0])",
            "first twenty \(ownTwenty[kind, default: 0]) of \(topics.count)",
            "model \(label)"
        )
    }
    print("PAGEKIND COMPLETE \(tag)")
}
