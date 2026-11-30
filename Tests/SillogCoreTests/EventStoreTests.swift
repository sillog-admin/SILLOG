import XCTest
import GRDB
@testable import SillogCore

final class EventStoreTests: XCTestCase {
    func testTextIsDeduplicatedByHash() throws {
        let store = EventStore(try SillogDatabase.inMemory())
        let a = try store.upsertText("hello world", source: "ax", at: 1)
        let b = try store.upsertText("hello world", source: "ocr", at: 2)
        let c = try store.upsertText("something else", source: "ax", at: 3)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertEqual(try store.texts(ids: [a, c]), [a: "hello world", c: "something else"])
    }

    func testUnprocessedOrderingAndMark() throws {
        let db = try SillogDatabase.inMemory()
        let store = EventStore(db)
        let second = try store.insert(Observation(ts: 20, trigger: "window_change", appBundle: "b", appName: "B"))
        let first = try store.insert(Observation(ts: 10, trigger: "app_activate", appBundle: "a", appName: "A"))
        XCTAssertEqual(try store.unprocessed(limit: 10).map(\.id), [first, second])
        XCTAssertEqual(try store.oldestUnprocessedTs(), 10)

        try db.writer.write { conn in
            var batch = BatchRecord(startedAt: 30, status: "ok")
            try batch.insert(conn)
            try EventStore.mark(conn, observationIds: [first], batchId: batch.id!)
        }
        XCTAssertEqual(try store.unprocessed(limit: 10).map(\.id), [second])
        XCTAssertEqual(try store.counts(since: 0).unprocessed, 1)
        XCTAssertEqual(try store.counts(since: 0).total, 2)
    }

    func testAttachTextAndScreenshot() throws {
        let store = EventStore(try SillogDatabase.inMemory())
        let id = try store.insert(Observation(ts: 1, trigger: "app_activate", appBundle: "a", appName: "A"))
        let textId = try store.upsertText("화면 텍스트", source: "ax", at: 1)
        try store.attach(observationId: id, textId: textId, screenshotPath: "/tmp/a.jpg")
        let loaded = try XCTUnwrap(store.recent(limit: 1).first)
        XCTAssertEqual(loaded.textId, textId)
        XCTAssertEqual(loaded.screenshotPath, "/tmp/a.jpg")
    }

    func testIdleSpansOpenAndClose() throws {
        let store = EventStore(try SillogDatabase.inMemory())
        try store.openIdle(at: 100)
        try store.openIdle(at: 110)          // 이미 열려 있으면 무시
        try store.closeIdle(at: 160)
        try store.closeIdle(at: 170)         // 열린 게 없으면 무시
        let spans = try store.idleSpans(from: 0, to: 1000)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans.first?.startTs, 100)
        XCTAssertEqual(spans.first?.endTs, 160)
        XCTAssertTrue(try store.idleSpans(from: 200, to: 300).isEmpty)
    }

    func testCollectedTextKeepsPlainLineBreaks() throws {
        let db = try SillogDatabase.inMemory()
        let store = EventStore(db)
        let text = try store.upsertText("발표 대본\u{2028}둘째 줄\u{2029}셋째\u{85}끝", source: "ax", at: 1)
        XCTAssertEqual(try store.upsertText("발표 대본\n둘째 줄\n셋째\n끝", source: "ax", at: 2), text)
        XCTAssertEqual(try store.texts(ids: [text]), [text: "발표 대본\n둘째 줄\n셋째\n끝"])
        let id = try store.insert(Observation(ts: 1, trigger: "app_activate", appBundle: "com.apple.Notes", appName: "메모", windowTitle: "메모\u{2028}제목"))
        try store.insertChatMessages([ChatMessage(ts: 1, tool: "claude-code", sessionId: "s", cwd: nil, text: "붙여 넣은\u{2028}글")])
        try db.writer.read { conn in
            XCTAssertEqual(try String.fetchOne(conn, sql: "SELECT window_title FROM observations WHERE id = ?", arguments: [id]), "메모\n제목")
            XCTAssertEqual(try String.fetchOne(conn, sql: "SELECT text FROM chat_messages"), "붙여 넣은\n글")
        }
    }

    func testMigrationGivesStoredRecordsPlainLineBreaks() throws {
        let queue = try DatabaseQueue()
        try SillogDatabase.migrator.migrate(queue, upTo: "v23-composed-file-keys")
        try queue.write { conn in
            try conn.execute(sql: "INSERT INTO text_snapshots(hash, source, text, created_at) VALUES ('raw', 'ax', ?, 1)", arguments: ["발표 대본\u{2028}둘째 줄"])
            try conn.execute(sql: "INSERT INTO observations(ts, trigger_kind, app_bundle, app_name, window_title) VALUES (1, 'app_activate', 'a', 'A', ?)", arguments: ["제목\u{2029}"])
            try conn.execute(sql: "INSERT INTO chat_messages(ts, tool, session_id, text, ingested_at) VALUES (1, 'claude-code', 's', ?, 1)", arguments: ["줄\u{85}바꿈"])
        }
        try SillogDatabase.migrator.migrate(queue)
        try queue.read { conn in
            XCTAssertEqual(try String.fetchOne(conn, sql: "SELECT text FROM text_snapshots"), "발표 대본\n둘째 줄")
            XCTAssertEqual(try String.fetchOne(conn, sql: "SELECT window_title FROM observations"), "제목\n")
            XCTAssertEqual(try String.fetchOne(conn, sql: "SELECT text FROM chat_messages"), "줄\n바꿈")
            // The search index is rebuilt for the new text, so a phrase across the old separator is found.
            XCTAssertEqual(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM text_snapshots_chat_fts WHERE text_snapshots_chat_fts MATCH ?", arguments: ["\"본\n둘\""]), 1)
        }
    }
}
