#if os(macOS)
import Foundation
import Photos
import SQLite3

/// Czyta biblioteki Zdjęć **tylko do odczytu** i tylko na macOS.
///
/// To świadome odstępstwo od zasady „PhotoKit, nie SQLite". Zasada broni
/// fundamentu: oceny, serie i usuwanie idą wyłącznie przez oficjalne API,
/// bo mają działać na obu platformach i przetrwać zmianę schematu. Panel
/// metadanych jest dodatkiem — gdy Apple przestawi kolumny, panel zgaśnie
/// i nic poza nim się nie stanie.
///
/// Baz **nie kopiujemy**: `Photos.sqlite` ma gigabajt, a wolnego miejsca na
/// dysku jest tu mniej niż samego archiwum. Otwieramy w miejscu, w trybie
/// `mode=ro`; jeśli to nie przejdzie (bywa, gdy Zdjęcia nie działają i nie ma
/// pliku `-shm`), schodzimy na `immutable=1`, który czyta sam plik główny.
actor MetadataStore {
    /// Jedno połączenie na aplikację. Panel metadanych i szukanie sięgają do
    /// tych samych plików, a każde otwarcie to osobny uchwyt do gigabajtowej
    /// bazy — nie ma powodu trzymać dwóch.
    static let shared = MetadataStore()

    private var search: OpaquePointer?
    private var library: OpaquePointer?
    /// Indeks wyszukiwania od macOS 27 — `psi.sqlite` zniknął, jest `leo.sqlite`
    /// o zupełnie innym układzie. Patrz `leoTerms`.
    private var leo: OpaquePointer?
    private var cache: [String: AssetMetadata] = [:]
    private var opened = false

    /// Powód, dla którego panel jest pusty — po to, żeby zamiast milczenia
    /// pokazać, co konkretnie zrobić.
    private(set) var failure: String?

    /// Czy brak danych bierze się z nienadanego pełnego dostępu do dysku.
    /// Wydzielone z komunikatu, bo ten jeden przypadek widok obsługuje
    /// przyciskiem, a nie zdaniem — patrz `MetadataPanel`.
    private(set) var needsFullDiskAccess = false

    /// Czy nie wiadomo, którą bibliotekę czytać — nie ma jej tam, gdzie
    /// szukamy, albo znaleziona nie ma baz. Widok podsuwa wtedy wybór
    /// biblioteki zamiast ustawień prywatności.
    private(set) var needsLibraryChoice = false

    /// Biblioteka wskazana ręcznie w eksporterze. Zwykła ścieżka, nie
    /// zakładka: eksporter nie jest w piaskownicy, a dostęp i tak daje mu
    /// pełny dostęp do dysku.
    static let chosenLibraryKey = "exporter.libraryPath"

    /// Biblioteka, którą czytamy, albo `nil`, gdy żadnej nie znaleźliśmy.
    private(set) var libraryRoot: URL?

    deinit {
        sqlite3_close(search)
        sqlite3_close(library)
        sqlite3_close(leo)
    }

    func metadata(for localIdentifier: String) -> AssetMetadata? {
        openIfNeeded()
        let uuid = String(localIdentifier.prefix(36))
        if let cached = cache[uuid] { return cached }

        var result = AssetMetadata()
        if search != nil {
            readSearchIndex(uuid: uuid, into: &result)
        } else {
            readLeoIndex(uuid: uuid, into: &result)
        }
        readExtendedAttributes(uuid: uuid, into: &result)

        cache[uuid] = result
        return result
    }

    func currentFailure() -> String? {
        openIfNeeded()
        return failure
    }

    func currentNeedsFullDiskAccess() -> Bool {
        openIfNeeded()
        return needsFullDiskAccess
    }

    func currentNeedsLibraryChoice() -> Bool {
        openIfNeeded()
        return needsLibraryChoice
    }

    func currentLibrary() -> URL? {
        openIfNeeded()
        return libraryRoot
    }

    /// Zamyka bazy i zapomina wszystko, co z nich wyczytał — po wskazaniu
    /// innej biblioteki albo nadaniu uprawnień następne pytanie otwiera od nowa.
    func reopen() {
        sqlite3_close(search); search = nil
        sqlite3_close(library); library = nil
        sqlite3_close(leo); leo = nil
        cache = [:]
        leoCache = nil
        failure = nil
        needsFullDiskAccess = false
        needsLibraryChoice = false
        libraryRoot = nil
        opened = false
    }

    /// Komplet cech jednego zdjęcia, tak jak je policzył system.
    struct Features: Sendable {
        var sharpness: Double = 0
        var exposure: Double = 0
        var faces: Int = 0
        var eyesClosed: Int = 0
        var smiles: Int = 0
        var isScreenshot: Bool = false
    }

    /// Cechy całej biblioteki, dwoma zapytaniami.
    ///
    /// Twarze idą osobno i **zagregowane do zdjęcia**, bo w bazie systemu są
    /// osobnymi wierszami — 18 tysięcy twarzy na 26 tysiącach zdjęć. Utrzymanie
    /// ich po naszej stronie jako osobnych bytów wymagałoby drugiego modelu
    /// i drugiej tabeli w pliku wymiany; policzone do liczby na zdjęciu
    /// mieszczą się w ocenie, która i tak jeździ między urządzeniami.
    ///
    /// Tracimy przez to pozycję twarzy w kadrze. Świadomie: do pytania „czy
    /// ktoś tu ma zamknięte oczy" pozycja nie jest potrzebna, a do rysowania
    /// ramek nie mamy widoku, który by je pokazywał.
    func features() -> [String: Features] {
        openIfNeeded()
        guard let library else { return [:] }

        var result: [String: Features] = [:]

        let assets = """
            SELECT a.ZUUID, m.ZBLURRINESSSCORE, m.ZEXPOSURESCORE, a.ZISDETECTEDSCREENSHOT
            FROM ZASSET a
            JOIN ZMEDIAANALYSISASSETATTRIBUTES m ON m.ZASSET = a.Z_PK
            WHERE a.ZUUID IS NOT NULL
            """
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(library, assets, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let uuid = Self.text(statement, 0) else { continue }
                var entry = Features()
                entry.sharpness = sqlite3_column_double(statement, 1)
                entry.exposure = sqlite3_column_double(statement, 2)
                entry.isScreenshot = sqlite3_column_int(statement, 3) != 0
                result[uuid] = entry
            }
        }
        sqlite3_finalize(statement)

        let faces = """
            SELECT a.ZUUID, COUNT(*),
                   SUM(CASE WHEN d.ZISLEFTEYECLOSED = 1 OR d.ZISRIGHTEYECLOSED = 1 THEN 1 ELSE 0 END),
                   SUM(CASE WHEN d.ZHASSMILE = 1 THEN 1 ELSE 0 END)
            FROM ZDETECTEDFACE d JOIN ZASSET a ON a.Z_PK = d.ZASSETFORFACE
            WHERE a.ZUUID IS NOT NULL
            GROUP BY a.ZUUID
            """
        statement = nil
        if sqlite3_prepare_v2(library, faces, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let uuid = Self.text(statement, 0) else { continue }
                var entry = result[uuid] ?? Features()
                entry.faces = Int(sqlite3_column_int(statement, 1))
                entry.eyesClosed = Int(sqlite3_column_int(statement, 2))
                entry.smiles = Int(sqlite3_column_int(statement, 3))
                result[uuid] = entry
            }
        }
        sqlite3_finalize(statement)

        return result
    }

    /// Pozostałe miary ze spisu `Measure.all`, spakowane dla każdego zdjęcia.
    ///
    /// **Sonda i odczyt w jednym.** Najpierw każda miara jest sprawdzana
    /// osobnym, pustym zapytaniem: jeśli wyrażenie się nie kompiluje, kolumny
    /// nie ma w tej wersji systemu i miara po prostu wypada. Zniknięcie
    /// kolumny po aktualizacji przestaje być awarią, a pojawienie się — jeśli
    /// dopiszemy ją do spisu — nie wymaga niczego więcej.
    ///
    /// Potem jedno zapytanie na całą bibliotekę, nie jedno na miarę. Przy
    /// czterdziestu miarach różnica to czterdzieści przebiegów po 26 tysiącach
    /// wierszy kontra jeden.
    /// Wyrażenia SQL nad aliasami `a` (ZASSET), `c` (ZCOMPUTEDASSETATTRIBUTES),
    /// `m` (ZMEDIAANALYSISASSETATTRIBUTES) i `x` (ZADDITIONALASSETATTRIBUTES),
    /// po kodzie miary ze spisu `Measure.all`. Tu, a nie przy samej mierze,
    /// bo `Measure` jedzie też do przeglądarek, które tych baz nie czytają.
    private static let measureExpressions: [UInt8: String] = [
        1: "a.ZOVERALLAESTHETICSCORE",
        2: "a.ZCURATIONSCORE",
        3: "a.ZICONICSCORE",
        4: "c.ZPLEASANTCOMPOSITIONSCORE",
        5: "c.ZPLEASANTLIGHTINGSCORE",
        6: "c.ZINTERESTINGSUBJECTSCORE",
        7: "c.ZWELLCHOSENSUBJECTSCORE",
        8: "c.ZWELLFRAMEDSUBJECTSCORE",
        9: "c.ZWELLTIMEDSHOTSCORE",
        10: "c.ZSHARPLYFOCUSEDSUBJECTSCORE",
        11: "c.ZLIVELYCOLORSCORE",
        12: "c.ZHARMONIOUSCOLORSCORE",
        13: "c.ZTASTEFULLYBLURREDSCORE",
        14: "c.ZPLEASANTPERSPECTIVESCORE",
        15: "c.ZPLEASANTSYMMETRYSCORE",
        16: "c.ZPLEASANTPATTERNSCORE",
        17: "c.ZPLEASANTREFLECTIONSSCORE",
        18: "c.ZPLEASANTPOSTPROCESSINGSCORE",
        19: "c.ZPLEASANTCAMERATILTSCORE",
        20: "c.ZNOISESCORE",
        21: "c.ZFAILURESCORE",
        22: "c.ZINTRUSIVEOBJECTPRESENCESCORE",
        23: "c.ZLOWLIGHT",
        24: "c.ZIMMERSIVENESSSCORE",
        25: "m.ZACTIVITYSCORE",
        26: "m.ZWALLPAPERSCORE",
        40: "CASE WHEN x.ZVIEWCOUNT = 0 THEN 1 END",
        41: "CASE WHEN x.ZSHARECOUNT > 0 THEN 1 END",
        42: "CASE WHEN a.ZFAVORITE = 1 THEN 1 END",
        43: "CASE WHEN a.ZAVALANCHEUUID IS NOT NULL THEN 1 END",
        44: "CASE WHEN a.ZDUPLICATEASSETVISIBILITYSTATE > 0 THEN 1 END",
        60: "CASE WHEN m.ZFACECOUNT = 0 THEN 1 END",
        61: "CASE WHEN x.ZHASPEOPLESCENEMIDORGREATERCONFIDENCE = 1 THEN 1 END",
        62: "CASE WHEN a.ZHDRTYPE > 0 THEN 1 END",
        63: "CASE WHEN a.ZDEPTHTYPE > 0 THEN 1 END",
        64: "CASE WHEN a.ZKIND = 1 THEN 1 END",
        65: "CASE WHEN (a.ZLATITUDE IS NULL OR a.ZLATITUDE <= -180) THEN 1 END",
        66: "CASE WHEN a.ZWIDTH * a.ZHEIGHT < 2000000 THEN 1 END",
    ]

    func measures() -> [String: Data] {
        // Nowa miara w spisie bez wyrażenia po cichu wypadałaby z eksportu.
        assert(Self.measureExpressions.count == Measure.all.count,
               "Every measure in Measure.all needs an expression in measureExpressions")
        openIfNeeded()
        guard let library else { return [:] }

        let from = """
            FROM ZASSET a
            LEFT JOIN ZCOMPUTEDASSETATTRIBUTES c ON c.ZASSET = a.Z_PK
            LEFT JOIN ZMEDIAANALYSISASSETATTRIBUTES m ON m.ZASSET = a.Z_PK
            LEFT JOIN ZADDITIONALASSETATTRIBUTES x ON x.ZASSET = a.Z_PK
            """

        var present: [(measure: Measure, expression: String)] = []
        for measure in Measure.all {
            guard let expression = Self.measureExpressions[measure.code] else { continue }
            var probe: OpaquePointer?
            let sql = "SELECT \(expression) \(from) LIMIT 0"
            if sqlite3_prepare_v2(library, sql, -1, &probe, nil) == SQLITE_OK {
                present.append((measure, expression))
            }
            sqlite3_finalize(probe)
        }
        guard !present.isEmpty else { return [:] }

        let columns = present.map(\.expression).joined(separator: ", ")
        let sql = "SELECT a.ZUUID, \(columns) \(from) WHERE a.ZUUID IS NOT NULL"

        var result: [String: Data] = [:]
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(library, sql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let uuid = Self.text(statement, 0) else { continue }
                var values: [UInt8: Float] = [:]
                for (offset, entry) in present.enumerated() {
                    let measure = entry.measure
                    let column = Int32(offset + 1)
                    guard sqlite3_column_type(statement, column) != SQLITE_NULL else { continue }
                    values[measure.code] = Float(sqlite3_column_double(statement, column))
                }
                if !values.isEmpty { result[uuid] = MeasurePacking.pack(values) }
            }
        }
        sqlite3_finalize(statement)
        return result
    }

    /// Ostrość policzona przez system, dla **całej biblioteki naraz**.
    ///
    /// Kolumna nazywa się `ZBLURRINESSSCORE`, ale nazwa kłamie: sprawdzone na
    /// zdjęciach z obu krańców skali — wysokie wartości to zdjęcia ostre,
    /// niskie to poruszenie i miękkość. Zwracamy więc **ostrość**, nie
    /// rozmycie, żeby nazwa po naszej stronie zgadzała się ze znaczeniem.
    ///
    /// Jedno zapytanie zamiast 26 tysięcy: odczyt po jednym zdjęciu ma sens
    /// przy panelu, gdzie patrzysz na jedno, ale nie przy zestawieniu, które
    /// z definicji sortuje wszystko.
    ///
    /// Dokładne zero odrzucamy jako **brak pomiaru**, nie zdjęcie beznadziejnie
    /// rozmyte. Takich wierszy jest kilkadziesiąt i żaden nie ma oryginału na
    /// dysku — to zdjęcia, których system jeszcze nie przeanalizował. Gdyby
    /// wpadły do zestawienia, zajęłyby sam jego początek i to one byłyby
    /// pierwszym, co zobaczysz.
    func sharpness() -> [String: Double] {
        openIfNeeded()
        guard let library else { return [:] }

        let sql = """
            SELECT a.ZUUID, m.ZBLURRINESSSCORE
            FROM ZASSET a JOIN ZMEDIAANALYSISASSETATTRIBUTES m ON m.ZASSET = a.Z_PK
            WHERE m.ZBLURRINESSSCORE IS NOT NULL AND m.ZBLURRINESSSCORE > 0
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(library, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }

        var scores: [String: Double] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let uuid = Self.text(statement, 0) else { continue }
            scores[uuid] = sqlite3_column_double(statement, 1)
        }
        return scores
    }

    /// Szukanie w drugą stronę: od słowa do zdjęć.
    ///
    /// Przeszukujemy `normalized_string`, bo indeks trzyma tam wersję bez
    /// znaków diakrytycznych i wielkich liter — „Wąsy" i „wasy" trafiają w to
    /// samo. Zapytanie składa ten sam zabieg po naszej stronie.
    ///
    /// Zwykłe `LIKE` zamiast indeksu pełnotekstowego, który tu leży: 56 tysięcy
    /// wierszy przelatuje w ćwierć sekundy, a `LIKE '%x%'` znajduje też środek
    /// słowa, czego indeks przedrostkowy nie potrafi.
    /// Słowa do wyszukiwania dla **całej** biblioteki, jednym zapytaniem —
    /// dla eksportera, żeby telefon mógł szukać bez tego indeksu.
    ///
    /// Klucz: UUID zdjęcia. Wartość: `normalized_string` z indeksu Apple
    /// (już bez wielkich liter i znaków diakrytycznych, czyli dokładnie to, po
    /// czym szuka `search`), unikalne, rozdzielone nową linią. Wszystkie
    /// kategorie — miejsca, osoby, sceny, okazje — poza nazwą pliku i modelem
    /// aparatu. Słowa z OCR od trzech liter i najwyżej 150 na zdjęcie: zrzut
    /// ekranu potrafi ich mieć setki, a do znalezienia wystarczają.
    func searchTerms() -> [String: String] {
        openIfNeeded()
        guard let search else { return leo.map(Self.leoTerms) ?? [:] }

        let sql = """
            SELECT a.uuid_0, a.uuid_1, g.category, g.normalized_string
            FROM ga JOIN groups g ON g.rowid = ga.groupid
            JOIN assets a ON a.rowid = ga.assetid
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(search, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }

        var terms: [String: [String]] = [:]
        var seen: [String: Set<String>] = [:]
        var words: [String: Int] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let category = Int(sqlite3_column_int(statement, 2))
            guard category != Category.filename, category != Category.cameraModel,
                  let text = Self.text(statement, 3), !text.isEmpty else { continue }
            let uuid = Self.compose(sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1))
            if category == Category.word {
                guard text.count >= 3, words[uuid, default: 0] < 150 else { continue }
            }
            guard seen[uuid, default: []].insert(text).inserted else { continue }
            if category == Category.word { words[uuid, default: 0] += 1 }
            terms[uuid, default: []].append(text)
        }
        return terms.mapValues { $0.joined(separator: "\n") }
    }

    /// Słowa z indeksu `leo.sqlite` (macOS 27 i nowsze).
    ///
    /// Układ ustalony na żywej bibliotece: `items` to zdjęcia (`type = 1`,
    /// `identifier` = UUID), a `lexeme_ids` — lista numerów haseł, każdy jako
    /// 4-bajtowa liczba little-endian. Hasła leżą w `lexicon` razem z kategorią.
    /// Sprawdzone na jednym zdjęciu: nazwa pliku, data, święto, miejsce i sceny
    /// zgadzały się ze sobą.
    ///
    /// Bierzemy kategorie treści: czas (1xxx), miejsca (2xxx), osoby i zwierzęta
    /// (3xxx), sceny, gatunki, zabytki, wydarzenia i tekst z OCR (4xxx), aparat,
    /// albumy i wspomnienia (6xxx–7xxx) oraz typ dokumentu (11000). Pomijamy
    /// techniczne (5xxx, 8xxx — pliki, identyfikatory, oceny; 9xxx, 10000) i
    /// **11010 — nazwiska odczytane z dokumentów tożsamości**: dane osobowe,
    /// niepotrzebne do znalezienia zdjęcia.
    /// Panel metadanych z indeksu `leo.sqlite` (macOS 27) — to samo, co
    /// `readSearchIndex` czytał z `psi.sqlite`. Układ bazy: patrz `leoTerms`.
    ///
    /// Jedno hasło ma wiele synonimów („Food", „Chow", „Meals"…); do panelu
    /// bierzemy pierwszy, czyli podstawowy. Osoby i zwierzęta mieszają imiona
    /// z ogólnikami („Person", „My Puppy") — ogólniki odpadają.
    private func readLeoIndex(uuid: String, into result: inout AssetMetadata) {
        guard let leo else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(leo, "SELECT lexeme_ids FROM items WHERE identifier = ? AND type = 1",
                                 -1, &statement, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(statement, 1, uuid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var ids: [UInt32] = []
        if sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) {
            let raw = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            for offset in stride(from: 0, to: raw.count - 3, by: 4) {
                ids.append(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
        }
        sqlite3_finalize(statement)
        guard !ids.isEmpty else { return }

        // Pierwsza treść każdego hasła, w kolejności wierszy słownika.
        var first: [UInt32: (category: Int, text: String)] = [:]
        let list = ids.map(String.init).joined(separator: ",")
        let sql = "SELECT lexeme_id, category, content FROM lexicon WHERE lexeme_id IN (\(list)) ORDER BY pk"
        guard sqlite3_prepare_v2(leo, sql, -1, &statement, nil) == SQLITE_OK else { return }
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = UInt32(sqlite3_column_int64(statement, 0))
            guard first[id] == nil, let text = Self.text(statement, 2), !text.isEmpty else { continue }
            first[id] = (Int(sqlite3_column_int(statement, 1)), text)
        }
        sqlite3_finalize(statement)

        Self.classify(ids, first: first, into: &result)
    }

    /// Rozkłada hasła zdjęcia na sekcje panelu. Wspólne dla panelu (jedno
    /// zdjęcie) i eksportu (cała biblioteka) — ta sama reguła w obu miejscach.
    private static func classify(
        _ ids: [UInt32], first: [UInt32: (category: Int, text: String)],
        into result: inout AssetMetadata
    ) {
        let generic: Set<String> = ["person", "persons", "people", "pet", "pets", "animal", "animals"]
        func isName(_ text: String) -> Bool {
            let lower = text.lowercased()
            return !generic.contains(lower) && !lower.hasPrefix("my ")
        }

        var place: [(rank: Int, value: String)] = []
        for id in ids {
            guard let (category, text) = first[id] else { continue }
            switch category {
            case 3000 where isName(text): result.people.append(text)
            case 3010 where isName(text): result.pets.append(text)
            case 4000, 4010: result.scenes.append(text)
            case 4120 where text.count >= 3: result.words.append(text)
            case 1030, 4090, 2240: result.occasion.append(text)
            case 8050: result.filename = text
            case 6000 where result.camera == nil: result.camera = text
            default:
                if let rank = leoPlaceOrder.firstIndex(of: category) {
                    place.append((rank, text))
                }
            }
        }
        result.place = unique(place.sorted { $0.rank < $1.rank }.map(\.value))
        result.scenes = unique(result.scenes)
        result.occasion = unique(result.occasion)
        result.people = unique(result.people)
        result.pets = unique(result.pets)
        result.words = Array(unique(result.words).prefix(60))
    }

    /// Kategorie, z których składa się panel — tylko te słownik musi trzymać
    /// w pamięci przy odczycie hurtowym.
    private static let panelCategories: Set<Int> = Set([3000, 3010, 4000, 4010, 4120,
        1030, 4090, 2240, 6000]).union(leoPlaceOrder)

    /// Panel **całej biblioteki** naraz, dla eksportera: sekcje z `leo.sqlite`
    /// jednym przejściem i technika z `Photos.sqlite` jednym zapytaniem.
    /// Po jednym zdjęciu, jak w panelu, byłoby 25 tysięcy zapytań.
    /// Kluczem jest UUID wielkimi literami, jak w `searchTerms`.
    func panels() -> [String: AssetMetadata] {
        openIfNeeded()
        var result: [String: AssetMetadata] = [:]

        if let leo {
            var first: [UInt32: (category: Int, text: String)] = [:]
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(leo, "SELECT lexeme_id, category, content FROM lexicon ORDER BY pk",
                                  -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    let id = UInt32(sqlite3_column_int64(statement, 0))
                    guard first[id] == nil else { continue }
                    let category = Int(sqlite3_column_int(statement, 1))
                    // Pierwszy wiersz hasła rozstrzyga — także gdy jego kategoria
                    // nie idzie do panelu; wtedy zapamiętujemy pusty ślad.
                    guard Self.panelCategories.contains(category),
                          let text = Self.text(statement, 2), !text.isEmpty else {
                        first[id] = (-1, "")
                        continue
                    }
                    first[id] = (category, text)
                }
            }
            sqlite3_finalize(statement)

            if sqlite3_prepare_v2(leo, "SELECT identifier, lexeme_ids FROM items WHERE type = 1",
                                  -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let uuid = Self.text(statement, 0),
                          let bytes = sqlite3_column_blob(statement, 1) else { continue }
                    let raw = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                    var ids: [UInt32] = []
                    ids.reserveCapacity(raw.count / 4)
                    for offset in stride(from: 0, to: raw.count - 3, by: 4) {
                        ids.append(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                    }
                    var entry = AssetMetadata()
                    Self.classify(ids, first: first, into: &entry)
                    entry.filename = nil
                    if entry != AssetMetadata() { result[uuid.uppercased()] = entry }
                }
            }
            sqlite3_finalize(statement)
        }

        if let library {
            let sql = """
                SELECT a.ZUUID, e.ZCAMERAMODEL, e.ZLENSMODEL, e.ZISO, e.ZAPERTURE,
                       e.ZSHUTTERSPEED, e.ZFOCALLENGTH, e.ZFLASHFIRED
                FROM ZASSET a JOIN ZEXTENDEDATTRIBUTES e ON e.ZASSET = a.Z_PK
                """
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(library, sql, -1, &statement, nil) == SQLITE_OK {
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let uuid = Self.text(statement, 0)?.uppercased() else { continue }
                    var entry = result[uuid] ?? AssetMetadata()
                    Self.fillTechnique(statement, from: 1, into: &entry)
                    if entry != AssetMetadata() { result[uuid] = entry }
                }
            }
            sqlite3_finalize(statement)
        }
        return result
    }

    /// Miejsca od najbardziej szczegółowego: lokal, dom, zabytek, obiekt, ulica,
    /// dzielnica, miejscowość, rzeka, hrabstwo, region, kraj. Kody krajów (2170)
    /// i kontynenty (2180–2190) pomijamy — nic nie dodają.
    private static let leoPlaceOrder = [2220, 2010, 4020, 2060, 2030, 2050, 2070, 2120,
                                        2090, 2100, 2080, 2210, 2110, 2130, 2140, 2160]

    private func leoSearch(_ text: String) -> Set<String> {
        guard let leo else { return [] }
        if leoCache.map({ $0.at < .now.addingTimeInterval(-300) }) ?? true {
            leoCache = (Self.leoTerms(leo), .now)
        }
        let needle = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .lowercased()
        return Set(leoCache?.terms.compactMap { $0.value.contains(needle) ? $0.key : nil } ?? [])
    }

    private static func leoTerms(_ leo: OpaquePointer) -> [String: String] {
        let ocr = 4120
        var lexicon: [UInt32: (text: String, isWord: Bool)] = [:]
        var statement: OpaquePointer?
        // Jedno hasło ma wiele wierszy: najpierw forma podstawowa („Samba"),
        // po niej synonimy („My Dog", „Pet", „Pets"…). Bierzemy **pierwszy**,
        // w kolejności `pk`, jak w `readLeoIndex` — nadpisywanie każdym kolejnym zostawiało
        // ostatni synonim i imię psa trafiało do pliku jako „pets".
        if sqlite3_prepare_v2(leo, "SELECT lexeme_id, category, content FROM lexicon ORDER BY pk",
                              -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                let category = Int(sqlite3_column_int(statement, 1))
                let included = (1000..<5000).contains(category) || (6000..<8000).contains(category)
                    || category == 11000
                guard included, let raw = text(statement, 2) else { continue }
                let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive],
                                         locale: nil).lowercased()
                guard !folded.isEmpty, category != ocr || folded.count >= 3 else { continue }
                let id = UInt32(sqlite3_column_int64(statement, 0))
                if lexicon[id] == nil { lexicon[id] = (folded, category == ocr) }
            }
        }
        sqlite3_finalize(statement)
        guard !lexicon.isEmpty else { return [:] }

        var result: [String: String] = [:]
        guard sqlite3_prepare_v2(leo, "SELECT identifier, lexeme_ids FROM items WHERE type = 1",
                                 -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let uuid = text(statement, 0), let bytes = sqlite3_column_blob(statement, 1) else { continue }
            let raw = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
            var seen = Set<String>()
            var terms: [String] = []
            var words = 0
            for offset in stride(from: 0, to: raw.count - 3, by: 4) {
                let id = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard let entry = lexicon[id], seen.insert(entry.text).inserted else { continue }
                if entry.isWord {
                    guard words < 150 else { continue }
                    words += 1
                }
                terms.append(entry.text)
            }
            if !terms.isEmpty { result[uuid.uppercased()] = terms.joined(separator: "\n") }
        }
        return result
    }

    /// Słowa z `leo.sqlite` trzymane w pamięci przez kilka minut — przeliczenie
    /// trwa ułamek sekundy, ale nie ma powodu robić go przy każdej literze.
    private var leoCache: (terms: [String: String], at: Date)?

    func search(_ text: String) -> Set<String> {
        openIfNeeded()
        guard text.count >= 2 else { return [] }
        // Od macOS 27 starego indeksu nie ma — bez tego szukanie po cichu
        // odpowiadało „nic nie pasuje" na wszystko.
        guard let search else { return leoSearch(text) }

        let needle = "%" + text.folding(
            options: [.diacriticInsensitive, .caseInsensitive], locale: nil
        ) + "%"

        let sql = """
            SELECT a.uuid_0, a.uuid_1 FROM assets a WHERE a.rowid IN (
                SELECT ga.assetid FROM groups g JOIN ga ON ga.groupid = g.rowid
                WHERE g.normalized_string LIKE ?
            )
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(search, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(
            statement, 1, needle, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        )

        var found = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            found.insert(Self.compose(
                sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1)
            ))
        }
        return found
    }

    /// Odwrotność `split`: dwie liczby z powrotem w napis UUID.
    private static func compose(_ low: Int64, _ high: Int64) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        var lower = UInt64(bitPattern: low)
        var upper = UInt64(bitPattern: high)
        for index in 0..<8 {
            bytes[index] = UInt8(lower & 0xFF)
            lower >>= 8
            bytes[index + 8] = UInt8(upper & 0xFF)
            upper >>= 8
        }
        let hex = bytes.map { String(format: "%02X", $0) }
        return [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]]
            .map { $0.joined() }
            .joined(separator: "-")
    }

    // MARK: - Otwieranie

    private func openIfNeeded() {
        guard !opened else { return }
        opened = true

        guard let root = Self.libraryURL() else {
            needsLibraryChoice = true
            failure = "Couldn't find your Photos library. Choose the library Photos uses."
            return
        }
        libraryRoot = root

        // Brak uprawnień i brak plików trzeba rozróżnić, **zanim** spróbujemy
        // otworzyć bazy. Dawniej oba kończyły się tym samym „potrzebny pełny
        // dostęp do dysku" — a użytkownik z biblioteką na dysku zewnętrznym
        // i starą, pustą biblioteką w ~/Pictures nadawał uprawnienie, restartował
        // Maca i dalej widział to samo zdanie (zgłoszenie z 28 listopada 2026).
        let database = root.appending(path: "database")
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: database.path)
        } catch let error as NSError where Self.isMissing(error) {
            needsLibraryChoice = true
            failure = "“\(root.deletingPathExtension().lastPathComponent)” has no library database. "
                + "Is it the library Photos uses? Choose the right one."
            return
        } catch {
            // Odmowa dostępu (EPERM) — właściwa droga to uprawnienie.
        }

        search = Self.open(root.appending(path: "database/search/psi.sqlite"))
        library = Self.open(root.appending(path: "database/Photos.sqlite"))
        leo = Self.open(root.appending(path: "database/search/leo.sqlite"))

        if search == nil && library == nil && leo == nil {
            // Pełnego dostępu do dysku nie da się poprosić okienkiem — Apple
            // wymaga, żeby człowiek dodał program ręcznie. Skoro tak, to
            // przynajmniej otwieramy mu właściwy panel; patrz `MetadataPanel`.
            needsFullDiskAccess = true
            failure = "We read technique and measures straight from the Photos library databases — "
                + "PhotoKit doesn't expose them. This needs Full Disk Access."
        }
    }

    private static func isMissing(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain {
            return error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError
        }
        return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    }

    /// Która biblioteka, w kolejności pewności:
    ///
    /// 1. wskazana ręcznie w eksporterze;
    /// 2. domyślna biblioteka aplikacji Zdjęcia — zakładka w jej ustawieniach.
    ///    To ta, którą otwierają Zdjęcia, i zwykle zarazem systemowa, czyli ta,
    ///    którą widzi PhotoKit. Dawniej szukaliśmy tylko w ~/Pictures, więc
    ///    biblioteka na dysku zewnętrznym była niewidoczna;
    /// 3. standardowa nazwa w ~/Pictures;
    /// 4. pierwszy pakiet w ~/Pictures, który ma bazę — pusta, porzucona
    ///    biblioteka nie przesłania tej prawdziwej.
    static func libraryURL() -> URL? {
        let files = FileManager.default
        if let chosen = UserDefaults.standard.string(forKey: chosenLibraryKey),
           files.fileExists(atPath: chosen) {
            return URL(fileURLWithPath: chosen)
        }
        if let photos = photosDefaultLibrary(), files.fileExists(atPath: photos.path) {
            return photos
        }

        let pictures = URL.picturesDirectory
        let standard = pictures.appending(path: "Photos Library.photoslibrary")
        if files.fileExists(atPath: standard.path) { return standard }

        let packages = (try? files.contentsOfDirectory(at: pictures, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "photoslibrary" } ?? []
        return packages.first { files.fileExists(atPath: $0.appending(path: "database").path) }
            ?? packages.first
    }

    private static func photosDefaultLibrary() -> URL? {
        let preferences = FileManager.default.homeDirectoryForCurrentUser.appending(
            path: "Library/Containers/com.apple.Photos/Data/Library/Preferences/com.apple.Photos.plist"
        )
        guard let values = NSDictionary(contentsOf: preferences) as? [String: Any],
              let bookmark = values["IPXDefaultLibraryURLBookmark"] as? Data
        else { return nil }
        var stale = false
        return try? URL(
            resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
            relativeTo: nil, bookmarkDataIsStale: &stale
        )
    }

    private static func open(_ url: URL) -> OpaquePointer? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        for parameters in ["?mode=ro", "?immutable=1"] {
            var handle: OpaquePointer?
            let uri = url.absoluteString + parameters
            let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
            if sqlite3_open_v2(uri, &handle, flags, nil) == SQLITE_OK, handle != nil {
                // Otwarcie potrafi się udać, a pierwszy odczyt dopiero pokazać,
                // że dziennika WAL nie da się przeczytać. Sprawdzamy od razu.
                if sqlite3_exec(handle, "SELECT 1 FROM sqlite_master LIMIT 1", nil, nil, nil) == SQLITE_OK {
                    return handle
                }
            }
            sqlite3_close(handle)
        }
        return nil
    }

    // MARK: - Indeks wyszukiwania

    /// Kategorie w `psi.sqlite`. Numery są nieudokumentowane — ustalone
    /// przez porównanie zawartości z tym, co pokazuje aplikacja Zdjęcia.
    private enum Category {
        static let poi = 1, street = 2, neighbourhood = 3, locality = 5
        static let county = 7, area = 9, region = 10, country = 12
        static let water = 14
        static let venueKind = 1003, holiday = 1103
        static let word = 1203
        static let person = 1300, pet = 1330
        static let scene = 1500, moment = 1600
        static let business = 1700, businessKind = 1701
        static let building = 1520
        static let filename = 2100, cameraModel = 2300

        /// Kolejność wyświetlania miejsca: od punktu do kraju.
        static let placeOrder = [poi, building, street, neighbourhood, locality,
                                 water, area, county, region, country]
    }

    private func readSearchIndex(uuid: String, into result: inout AssetMetadata) {
        guard let search, let (low, high) = Self.split(uuid: uuid) else { return }

        let sql = """
            SELECT g.category, g.content_string, g.score
            FROM ga JOIN groups g ON g.rowid = ga.groupid
            WHERE ga.assetid = (SELECT rowid FROM assets WHERE uuid_0 = ? AND uuid_1 = ?)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(search, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, low)
        sqlite3_bind_int64(statement, 2, high)

        var place: [(rank: Int, value: String)] = []
        var scenes: [(score: Double, value: String)] = []

        while sqlite3_step(statement) == SQLITE_ROW {
            let category = Int(sqlite3_column_int(statement, 0))
            guard let text = Self.text(statement, 1) else { continue }
            let score = sqlite3_column_double(statement, 2)

            switch category {
            case Category.person: result.people.append(text)
            case Category.pet: result.pets.append(text)
            case Category.scene: scenes.append((score, text))
            case Category.filename: result.filename = text
            case Category.cameraModel: result.camera = text
            case Category.word where text.count >= 3: result.words.append(text)
            case Category.moment, Category.holiday, Category.business,
                 Category.businessKind, Category.venueKind:
                result.occasion.append(text)
            default:
                if let rank = Category.placeOrder.firstIndex(of: category) {
                    place.append((rank, text))
                }
            }
        }

        // Etykiety schodzą od najpewniejszej — pierwsze pięć niesie prawie całą
        // treść zdjęcia, reszta to ogólniki w rodzaju „Outdoor".
        result.scenes = scenes.sorted { $0.score > $1.score }.map(\.value)
        result.place = place.sorted { $0.rank < $1.rank }.map(\.value)
        result.occasion = Self.unique(result.occasion)
        result.people = Self.unique(result.people)
        result.words = Array(Self.unique(result.words).prefix(60))
    }

    /// UUID w `psi.sqlite` leży jako dwie liczby: bajty 0–7 i 8–15 czytane
    /// jako little-endian. Zweryfikowane na 40 zdjęciach — 38 trafień, dwa
    /// braki to zdjęcia dodane po ostatniej indeksacji.
    private static func split(uuid: String) -> (Int64, Int64)? {
        guard let value = UUID(uuidString: uuid) else { return nil }
        let bytes = withUnsafeBytes(of: value.uuid) { Array($0) }
        func int64(_ slice: ArraySlice<UInt8>) -> Int64 {
            slice.reversed().reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        }
        return (int64(bytes[0..<8]), int64(bytes[8..<16]))
    }

    /// Napisy w indeksie są zakończone bajtem zerowym i bywają obudowane
    /// spacjami — bez czyszczenia „Sky\0" nie zrówna się z niczym.
    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard let raw = sqlite3_column_text(statement, column) else { return nil }
        let cleaned = String(cString: raw)
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    // MARK: - Technika zdjęcia

    /// Tu UUID jest zwykłym napisem i jest zaindeksowany, więc odczyt kosztuje
    /// ułamek milisekundy mimo gigabajtowego pliku.
    private func readExtendedAttributes(uuid: String, into result: inout AssetMetadata) {
        guard let library else { return }

        let sql = """
            SELECT e.ZCAMERAMODEL, e.ZLENSMODEL, e.ZISO, e.ZAPERTURE,
                   e.ZSHUTTERSPEED, e.ZFOCALLENGTH, e.ZFLASHFIRED
            FROM ZASSET a JOIN ZEXTENDEDATTRIBUTES e ON e.ZASSET = a.Z_PK
            WHERE a.ZUUID = ?
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(library, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, uuid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else { return }

        Self.fillTechnique(statement, from: 0, into: &result)
    }

    /// Kolumny: model aparatu, obiektyw, ISO, przysłona, czas, ogniskowa, błysk —
    /// od `start`. NULL znaczy „nie wiadomo" i zostawia pole puste.
    private static func fillTechnique(_ statement: OpaquePointer?, from start: Int32,
                                      into result: inout AssetMetadata) {
        func has(_ i: Int32) -> Bool { sqlite3_column_type(statement, start + i) != SQLITE_NULL }
        if let model = text(statement, start) { result.camera = model }
        if let lens = text(statement, start + 1) { result.lens = lens }
        if has(2) { result.iso = Int(sqlite3_column_int(statement, start + 2)) }
        if has(3) { result.aperture = sqlite3_column_double(statement, start + 3) }
        if has(4) { result.shutter = sqlite3_column_double(statement, start + 4) }
        if has(5) { result.focalLength = sqlite3_column_double(statement, start + 5) }
        if has(6) { result.flash = sqlite3_column_int(statement, start + 6) != 0 }
    }
}
#endif
