import AppKit
import XCTest
@testable import TakeAShot

final class ScreenshotTableTests: XCTestCase {
    private typealias Reader = ScreenshotTableReader

    @MainActor
    func testDetectorReceivesBakedVisiblePixelsInsteadOfTheOriginalImage() async throws {
        let capture = CapturedImage(
            id: UUID(), kind: .area, title: "Table", createdAt: .now,
            image: try TestImage.solid(width: 8, height: 6, color: .white),
            pixelSize: .init(width: 8, height: 6)
        )
        let crop = NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1)
        let document = AnnotationDocument(
            captureID: capture.id,
            items: [.highlight(.init(id: UUID(), rect: crop, color: .red, amount: 1))],
            cropRect: crop
        )
        let source = AppState.TableSource(capture: capture, document: document)
        let image = try await source.render()
        let tables = try await Reader.read(image) { rendered in
            XCTAssertEqual(rendered.width, 4)
            XCTAssertEqual(rendered.height, 6)
            XCTAssertLessThan(try TestImage.pixelColor(in: rendered, x: 2, y: 2).greenComponent, 0.3)
            return [.init(
                bounds: .zero, rowCount: 1, columnCount: 1,
                cells: [.init(rows: 0...0, columns: 0...0, text: "Visible")]
            )]
        }
        XCTAssertEqual(tables.first?.rows, [["Visible"]])
    }

    func testReadSortsTablesAndPreservesEmptySlotsAndMergedCells() async throws {
        let image = try TestImage.solid(width: 8, height: 6, color: .white)
        func single(_ text: String, x: Int, y: Int) -> Reader.Detection {
            Reader.Detection(
                bounds: CGRect(x: x, y: y, width: 2, height: 2),
                rowCount: 1, columnCount: 1,
                cells: [.init(rows: 0...0, columns: 0...0, text: text)]
            )
        }
        let merged = Reader.Cell(rows: 0...1, columns: 0...1, text: "  Summary  ")
        let grid = Reader.Detection(
            bounds: CGRect(x: 0, y: 4, width: 3, height: 2),
            rowCount: 3, columnCount: 3,
            cells: [
                .init(rows: 2...2, columns: 2...2, text: "007"),
                merged, merged,
                .init(rows: 1...1, columns: 2...2, text: "Total")
            ]
        )
        let tables = try await Reader.read(image) { source in
            XCTAssertEqual(source.width, 8)
            return [single("Bottom", x: 0, y: 0), single("Right", x: 4, y: 4), grid, single(" ", x: 2, y: 1)]
        }
        XCTAssertEqual(tables.map(\.rows), [
            [["Summary", "", ""], ["", "", "Total"], ["", "", "007"]],
            [["Right"]],
            [["Bottom"]]
        ])
    }

    func testEmptyResultsAndInvalidIndicesFailBeforeEditing() async throws {
        let image = try TestImage.solid(width: 8, height: 6, color: .white)
        do {
            _ = try await Reader.read(image) { _ in [] }
            XCTFail("Expected an empty detection error")
        } catch {
            XCTAssertEqual(error as? Reader.Failure, .noTables)
        }
        let cell = Reader.Cell(rows: 0...0, columns: 1...2, text: "outside")
        let invalid = Reader.Detection(bounds: .zero, rowCount: 2, columnCount: 2, cells: [cell])
        XCTAssertThrowsError(try invalid.table()) {
            XCTAssertEqual($0 as? Reader.Failure, .invalidTable)
        }
        let enormous = Reader.Detection(bounds: .zero, rowCount: .max, columnCount: .max, cells: [cell])
        XCTAssertThrowsError(try enormous.table()) {
            XCTAssertEqual($0 as? Reader.Failure, .tooLarge)
        }
        XCTAssertThrowsError(try ScreenshotTable(rows: [["A"], ["1", "2"]]).serialized(as: .json))
    }

    func testCancellationWhileRecognizingDiscardsLateResult() async throws {
        let image = try TestImage.solid(width: 8, height: 6, color: .white)
        let operation = Task {
            try await Reader.read(image) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            }
        }
        do {
            _ = try await operation.value
            XCTFail("Cancelled recognition must not return results")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRecognitionFailureReachesTheCaller() async throws {
        let image = try TestImage.solid(width: 8, height: 6, color: .white)
        do {
            _ = try await Reader.read(image) { _ in throw CocoaError(.fileReadCorruptFile) }
            XCTFail("Expected the recognizer error")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile)
        }
    }

    func testCSVPreservesEditsQuotesCommasLineBreaksAndEmptyCells() throws {
        var table = ScreenshotTable(rows: [["City", "Note", "Count"], ["Porto", "n/a", ""]])
        table.rows[1][1] = "one, \"two\"\nthree"
        XCTAssertEqual(
            try table.serialized(as: .csv),
            "City,Note,Count\r\nPorto,\"one, \"\"two\"\"\nthree\","
        )
    }

    func testSpreadsheetFormatsProtectFormulasAndPreserveSignedNumbers() throws {
        let table = ScreenshotTable(rows: [
            ["=1+2", "  -A1", "+SUM(A1)", "@A2", "＝1", "-2.50", "+7", "ID"],
            ["1", "2", "3", "4", "5", "6", "7", "008"]
        ])
        let safe = ["'=1+2", "'  -A1", "'+SUM(A1)", "'@A2", "'＝1", "-2.50", "+7", "ID"]
        XCTAssertTrue(try table.serialized(as: .csv).hasPrefix(safe.joined(separator: ",")))
        XCTAssertTrue(try table.serialized(as: .tsv).hasPrefix(safe.joined(separator: "\t")))
        XCTAssertEqual(table.rows[0][0], "=1+2")
        let unsafe = ScreenshotTable(rows: [["\t=1", "one\ttwo\r\nthree"]])
        XCTAssertEqual(try unsafe.serialized(as: .tsv), "' =1\tone two three")
        XCTAssertEqual(try unsafe.serialized(as: .csv), "\"'\t=1\",\"one\ttwo\r\nthree\"")
    }

    func testMarkdownEscapesPipesAndKeepsFirstRowAsDataWithoutHeaders() throws {
        let table = ScreenshotTable(rows: [["a|b", "<tag>\nline"]])
        XCTAssertEqual(
            try table.serialized(as: .markdown),
            "| column_1 | column_2 |\n| --- | --- |\n| a\\|b | &lt;tag&gt;<br>line |"
        )
    }

    func testJSONRetainsEveryCellForDuplicateAndMissingHeaders() throws {
        var table = ScreenshotTable(rows: [["ID", "id", "", "id_2"], ["0001", "=2", "", "Porto"]])
        let text = try table.serialized(as: .json)
        let parsed = try JSONDecoder().decode([[String: String]].self, from: Data(text.utf8))
        XCTAssertEqual(parsed, [["ID": "0001", "id_2": "=2", "column_3": "", "id_2_2": "Porto"]])
        table.firstRowIsHeader = false
        let withData = try table.serialized(as: .json)
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(withData.utf8))
        XCTAssertEqual(rows.map { $0["column_1"] }, ["ID", "0001"])
    }

    func testSQLQuotesIdentifiersAndValuesAsText() throws {
        var table = ScreenshotTable(rows: [["Order", "A\"B"], ["001", "O'Neill"], ["002", ""]])
        table.sqlTableName = "My \"Table\""
        XCTAssertEqual(
            try table.serialized(as: .sql),
            "INSERT INTO \"My \"\"Table\"\"\" (\"Order\", \"A\"\"B\") VALUES\n('001', 'O''Neill'),\n('002', '');"
        )
    }
}
