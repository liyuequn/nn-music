import Foundation

struct ToolCardItem: Identifiable, Codable {
    let id: String
    let name: String
    var title: String
    var subtitle: String
    var status: Status
    var videoId: String?

    enum Status: String, Codable {
        case running
        case success
        case failed
    }
}

struct ChatBubbleMessage: Identifiable, Codable {
    let id: UUID
    let role: Role
    var text: String
    var reasoning: String
    var toolCards: [ToolCardItem]
    let timestamp: Date

    enum Role: String, Codable {
        case user
        case assistant
        case systemError
    }

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        reasoning: String = "",
        toolCards: [ToolCardItem] = [],
        timestamp: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.reasoning = reasoning
        self.toolCards = toolCards
        self.timestamp = timestamp
    }
}

struct UserMemoryItem: Identifiable, Codable, Hashable {
    let id: String
    var fact: String
    let createdAt: Date

    init(id: String = UUID().uuidString, fact: String, createdAt: Date = Date()) {
        self.id = id
        self.fact = fact
        self.createdAt = createdAt
    }
}

/// Persists DSH conversation history (chat_history.json) and long-term listening preferences (dsh_memory.json)
/// inside Documents/FreeMusic/ so chat context and memories survive app kills and updates.
final class ChatMemoryStore {
    private let historyURL: URL
    private let memoryURL: URL
    private let maxStoredMessages = 120

    init(baseDirectory: URL) {
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        self.historyURL = baseDirectory.appendingPathComponent("chat_history.json")
        self.memoryURL = baseDirectory.appendingPathComponent("dsh_memory.json")
    }

    // MARK: - Chat History

    func loadMessages() -> [ChatBubbleMessage] {
        guard FileManager.default.fileExists(atPath: historyURL.path),
              let data = try? Data(contentsOf: historyURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var loaded = try? decoder.decode([ChatBubbleMessage].self, from: data) else {
            return []
        }
        // Any tool card that was mid-flight when the app got killed should not stay spinning forever
        for i in loaded.indices {
            for j in loaded[i].toolCards.indices where loaded[i].toolCards[j].status == .running {
                loaded[i].toolCards[j].status = .failed
                loaded[i].toolCards[j].subtitle = "上次操作因退出中断"
            }
        }
        return loaded
    }

    func saveMessages(_ messages: [ChatBubbleMessage]) {
        let trimmed = Array(messages.suffix(maxStoredMessages))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(trimmed) {
            try? data.write(to: historyURL, options: .atomic)
        }
    }

    func clearMessages() {
        try? FileManager.default.removeItem(at: historyURL)
    }

    // MARK: - Long-Term User Taste Memory

    func loadMemories() -> [UserMemoryItem] {
        guard FileManager.default.fileExists(atPath: memoryURL.path),
              let data = try? Data(contentsOf: memoryURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([UserMemoryItem].self, from: data)) ?? []
    }

    func saveMemories(_ items: [UserMemoryItem]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(items) {
            try? data.write(to: memoryURL, options: .atomic)
        }
    }
}
