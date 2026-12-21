import Foundation
import PaperDeskCore
import PaperDeskStorage

/// Populated tables from v0.7.4 and v0.8.0 (cc5eb7c). Empty tables are
/// left for the normal migration to create.
///
/// The fixtures are created under a fresh temporary directory and never use
/// the user's configured PaperDesk library. Keeping the SQL here makes this
/// check runnable from a packaged paperdesk-check binary without requiring a
/// git checkout or network access.
enum LegacyCheck {
    private enum Fixture: String {
        case v074 = "v0.7.4"
        case v080 = "v0.8.0"

        var userVersion: Int { self == .v074 ? 9 : 12 }
        var expectedProjectNumber: Int { self == .v074 ? 1 : 42 }
        var paperID: String { "\(rawValue)-paper" }
        var paperHash: String { "\(rawValue)-hash" }
    }

    private static let paperTitle = "Historical Paper"
    private static let paperFileName = "historical.pdf"
    private static let contextID = "legacy-context"
    private static let noteID = "legacy-note"
    private static let snapshotID = "legacy-snapshot"
    private static let timestamp = Date(timeIntervalSince1970: 1_700_000_000)

    static func run() throws {
        try verify(.v074)
        try verify(.v080)
    }

    private static func sqlQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private static func createFixture(_ fixture: Fixture, at database: URL) throws {
        let projectColumn = fixture == .v080 ? ",\n            project_number INTEGER" : ""
        let snapshotColumns = fixture == .v080
            ? ",\n            goal_link_json TEXT,\n            suggestion_goal_link_json TEXT,\n            external_turn_json TEXT"
            : ""
        // Freeze the wire format instead of round-tripping the current models.
        let stateJSON = """
        {"paperID":"\(fixture.paperID)","documentHash":"\(fixture.paperHash)","pageIndex":3,
         "visibleRegions":[],"selections":[],"nextLabel":2,"updatedAt":721692800,"focusedContextID":"legacy-context"}
        """
        let chatJSON = """
        {"readingInstructions":"Historical instructions","threadID":"legacy-thread","messages":[
          {"id":"legacy-question","role":"user","text":"What survives?","pageLabel":"4","sourcePageIndex":3,"createdAt":721692800},
          {"id":"legacy-answer","role":"assistant","text":"The historical record survives.","pageLabel":"4","sourcePageIndex":3,"createdAt":721692801}
        ]}
        """
        let originSQL = fixture == .v080 ? sqlQuote(#"{"clientName":"Codex","clientVersion":"0.8.0"}"#) : "NULL"
        let kindSQL = fixture == .v080 ? "'annotation'" : "NULL"
        let discussionSQL = fixture == .v080 ? "'legacy-answer'" : "NULL"
        let projectNumberSQL = fixture == .v080 ? ",42" : ""
        let snapshotValues = fixture == .v080 ? ",NULL,NULL,NULL" : ""

        let script = """
        PRAGMA foreign_keys = ON;
        CREATE TABLE IF NOT EXISTS papers (
            id TEXT PRIMARY KEY NOT NULL,
            title TEXT NOT NULL,
            file_name TEXT NOT NULL,
            file_hash TEXT NOT NULL UNIQUE,
            page_count INTEGER NOT NULL CHECK(page_count > 0),
            last_page_index INTEGER NOT NULL DEFAULT 0 CHECK(last_page_index >= 0),
            tags_json TEXT NOT NULL DEFAULT '[]',
            reading_state TEXT NOT NULL DEFAULT 'unread',
            bibtex TEXT NOT NULL DEFAULT '',
            added_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            project_name TEXT NOT NULL DEFAULT ''\(projectColumn)
        );
        CREATE TABLE IF NOT EXISTS contexts (
            id TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            document_hash TEXT NOT NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            page_label TEXT NOT NULL,
            text TEXT NOT NULL,
            regions_json TEXT NOT NULL,
            image_relative_path TEXT,
            created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS notes (
            id TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            context_id TEXT REFERENCES contexts(id) ON DELETE SET NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            page_label TEXT NOT NULL,
            quote TEXT NOT NULL,
            content TEXT NOT NULL,
            source TEXT NOT NULL,
            status TEXT NOT NULL,
            revision INTEGER NOT NULL CHECK(revision > 0),
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            idempotency_key TEXT UNIQUE,
            request_payload TEXT NOT NULL,
            origin_json TEXT,
            kind TEXT,
            discussion_id TEXT
        );
        CREATE INDEX IF NOT EXISTS notes_paper_index ON notes(paper_id, page_index, created_at);
        CREATE INDEX IF NOT EXISTS contexts_paper_index ON contexts(paper_id, page_index);
        CREATE TABLE IF NOT EXISTS reading_states (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            document_hash TEXT NOT NULL,
            page_index INTEGER NOT NULL CHECK(page_index >= 0),
            visible_regions_json TEXT NOT NULL,
            selections_json TEXT NOT NULL,
            next_label INTEGER NOT NULL CHECK(next_label >= 0),
            updated_at REAL NOT NULL,
            focused_context_id TEXT
        );
        CREATE TABLE IF NOT EXISTS reading_snapshots (
            id TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            document_hash TEXT NOT NULL,
            state_json TEXT NOT NULL,
            reading_goal TEXT NOT NULL,
            created_at REAL NOT NULL\(snapshotColumns)
        );
        CREATE INDEX IF NOT EXISTS reading_snapshots_paper_index ON reading_snapshots(paper_id, created_at);
        CREATE TABLE IF NOT EXISTS note_contexts (
            note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
            context_id TEXT NOT NULL REFERENCES contexts(id) ON DELETE CASCADE,
            context_index INTEGER NOT NULL CHECK(context_index >= 0),
            PRIMARY KEY(note_id, context_id),
            UNIQUE(note_id, context_index)
        );
        CREATE INDEX IF NOT EXISTS note_contexts_note_index ON note_contexts(note_id, context_index);
        CREATE TABLE IF NOT EXISTS discussion_requests (
            idempotency_key TEXT PRIMARY KEY NOT NULL,
            paper_id TEXT NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            payload TEXT NOT NULL,
            response_id TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS paper_chats (
            paper_id TEXT PRIMARY KEY NOT NULL REFERENCES papers(id) ON DELETE CASCADE,
            session_json TEXT NOT NULL
        );
        INSERT INTO papers
            (id,title,file_name,file_hash,page_count,last_page_index,tags_json,reading_state,bibtex,added_at,updated_at,project_name\(fixture == .v080 ? ",project_number" : ""))
        VALUES
            (\(sqlQuote(fixture.paperID)),\(sqlQuote(paperTitle)),\(sqlQuote(paperFileName)),\(sqlQuote(fixture.paperHash)),5,3,'["legacy","migration"]','reading',\(sqlQuote("@article{legacy,title={Historical Paper}}")),\(timestamp.timeIntervalSince1970),\(timestamp.timeIntervalSince1970),\(sqlQuote("Legacy project"))\(projectNumberSQL));
        INSERT INTO contexts
            (id,paper_id,document_hash,page_index,page_label,text,regions_json,image_relative_path,created_at)
        VALUES
            (\(sqlQuote(contextID)),\(sqlQuote(fixture.paperID)),\(sqlQuote(fixture.paperHash)),3,'4',\(sqlQuote("A preserved historical passage")), '[]',NULL,\(timestamp.timeIntervalSince1970));
        INSERT INTO notes
            (id,paper_id,context_id,page_index,page_label,quote,content,source,status,revision,created_at,updated_at,idempotency_key,request_payload,origin_json,kind,discussion_id)
        VALUES
            (\(sqlQuote(noteID)),\(sqlQuote(fixture.paperID)),\(sqlQuote(contextID)),3,'4',\(sqlQuote("A preserved historical passage")),\(sqlQuote("This note must survive migration.")),'legacy','accepted',1,\(timestamp.timeIntervalSince1970),\(timestamp.timeIntervalSince1970),\(sqlQuote("legacy-note-key")),'{}',\(originSQL),\(kindSQL),\(discussionSQL));
        INSERT INTO reading_states
            (paper_id,document_hash,page_index,visible_regions_json,selections_json,next_label,updated_at,focused_context_id)
        VALUES
            (\(sqlQuote(fixture.paperID)),\(sqlQuote(fixture.paperHash)),3,'[]','[]',2,\(timestamp.timeIntervalSince1970),\(sqlQuote(contextID)));
        INSERT INTO reading_snapshots
            (id,paper_id,document_hash,state_json,reading_goal,created_at\(fixture == .v080 ? ",goal_link_json,suggestion_goal_link_json,external_turn_json" : ""))
        VALUES
            (\(sqlQuote(snapshotID)),\(sqlQuote(fixture.paperID)),\(sqlQuote(fixture.paperHash)),\(sqlQuote(stateJSON)),\(sqlQuote("Preserve this goal")),\(timestamp.timeIntervalSince1970)\(snapshotValues));
        INSERT INTO note_contexts (note_id,context_id,context_index)
        VALUES (\(sqlQuote(noteID)),\(sqlQuote(contextID)),0);
        INSERT INTO discussion_requests (idempotency_key,paper_id,payload,response_id)
        VALUES (\(sqlQuote("legacy-discussion-key")),\(sqlQuote(fixture.paperID)),\(sqlQuote("{\"question\":\"What survives?\"}")),\(sqlQuote("legacy-answer")));
        INSERT INTO paper_chats (paper_id,session_json)
        VALUES (\(sqlQuote(fixture.paperID)),\(sqlQuote(chatJSON)));
        PRAGMA user_version = \(fixture.userVersion);
        """
        _ = try Verification.runSQLite(database: database, script: script)
    }

    private static func verify(_ fixture: Fixture) throws {
        let root = try Verification.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let database = library.appendingPathComponent("library.sqlite")
        try createFixture(fixture, at: database)

        func inspect(_ store: LibraryStore, phase: String) throws {
            let papers = try store.papers()
            try Verification.require(papers.count == 1, "\(fixture.rawValue) \(phase): should retain one paper")
            let paper = try store.paper(id: fixture.paperID)
            try Verification.require(paper.title == paperTitle && paper.fileName == paperFileName,
                        "\(fixture.rawValue) \(phase): paper metadata was not preserved")
            try Verification.require(paper.fileHash == fixture.paperHash && paper.lastPageIndex == 3,
                        "\(fixture.rawValue) \(phase): paper reading position was not preserved")
            try Verification.require(paper.projectNumber == fixture.expectedProjectNumber,
                        "\(fixture.rawValue) \(phase): project number migration was not preserved")

            let notes = try store.notes(paperID: fixture.paperID)
            try Verification.require(notes.count == 1, "\(fixture.rawValue) \(phase): note count changed")
            let note = notes[0]
            try Verification.require(note.id == noteID && note.content == "This note must survive migration.",
                        "\(fixture.rawValue) \(phase): note content was not preserved")
            try Verification.require(note.contextID == contextID && note.pageIndex == 3,
                        "\(fixture.rawValue) \(phase): note context was not preserved")
            if fixture == .v080 {
                try Verification.require(note.kind == "annotation" && note.discussionID == "legacy-answer" && note.origin?.clientName == "Codex",
                            "\(fixture.rawValue) \(phase): note provenance was not preserved")
            }

            let state = try store.readingState(paperID: fixture.paperID)
            try Verification.require(state.pageIndex == 3 && state.documentHash == fixture.paperHash
                        && state.focusedContextID == contextID,
                        "\(fixture.rawValue) \(phase): reading state was not preserved")
            let snapshot = try store.readingSnapshot(id: snapshotID)
            try Verification.require(snapshot?.readingGoal == "Preserve this goal"
                        && snapshot?.state.pageIndex == 3,
                        "\(fixture.rawValue) \(phase): reading snapshot was not preserved")

            let chat = try store.chatSession(paperID: fixture.paperID)
            try Verification.require(chat.messages.count == 2
                        && chat.messages.last?.text == "The historical record survives.",
                        "\(fixture.rawValue) \(phase): discussion history was not preserved")
        }

        do {
            let store = try LibraryStore(rootURL: library)
            try inspect(store, phase: "after first open")
        }
        let firstVersion = try Verification.sqliteInteger(database: database, query: "PRAGMA user_version;\n")
        try Verification.require(firstVersion == 13, "\(fixture.rawValue): migration should finish at schema version 13")

        do {
            let reopened = try LibraryStore(rootURL: library)
            try inspect(reopened, phase: "after second open")
        }
        let secondVersion = try Verification.sqliteInteger(database: database, query: "PRAGMA user_version;\n")
        try Verification.require(secondVersion == firstVersion,
                    "\(fixture.rawValue): reopening must not change the migrated schema version")
    }
}
