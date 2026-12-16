import Foundation

// Made for you season and weather cards (MixMoments): holiday windows in both
// hemispheres, weather → card, which songs count as Christmas / Halloween,
// Christmas sitting out of season, the holiday picker, and a season taste
// steering the picker. Compiled with the real MixMoments, VibeEngine,
// VibeFeedback, MoodVibe, SessionFlow, Energy, GenreNormalizer, ListenerMemory
// and SubsonicModels (see run-mix-moments-tests.sh).

// MARK: - Stubs for app types the compiled files mention

enum Formatters {
    static func duration(seconds: Int) -> String { "\(seconds / 60):\(seconds % 60)" }
    static func longDuration(seconds: Int) -> String { duration(seconds: seconds) }
}

enum ArtistCredits {
    static func display(for song: Song) -> String { song.artist ?? "" }
}

/// Only `Daypart` is reached (VibeFeedbackStore maps "Morning Mix" etc.).
enum MadeForYouStore {
    enum Daypart: String, CaseIterable {
        case morning, afternoon, evening, night
        var title: String { rawValue.capitalized + " Mix" }
        var vibe: MoodVibe { .chill }
    }
}

// MARK: - Helpers

var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message())\n", stderr)
    }
}

func song(
    _ id: String,
    _ title: String,
    artist: String = "Someone",
    album: String? = nil,
    genre: String? = nil,
    duration: Int = 200,
    extra: [String: Any] = [:]
) -> Song {
    var json: [String: Any] = [
        "id": id,
        "title": title,
        "artist": artist,
        "artistId": "ar-\(artist.lowercased())",
        "album": album ?? "\(artist) Record",
        "albumId": "al-\(artist.lowercased())",
        "duration": duration,
    ]
    if let genre { json["genre"] = genre }
    for (key, value) in extra { json[key] = value }
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(Song.self, from: data)
}

/// Repeatable "random" for the samplers.
final class Dice {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }
    func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(UInt64(1) << 53)
    }
}

let newYork = TimeZone(identifier: "America/New_York")!
let cal = MixMoments.calendar(newYork)

func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
    cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
}

let us = MixMoments.Place(southern: false, american: true, saysFall: true)
let uk = MixMoments.Place(southern: false, american: false, saysFall: false)
let au = MixMoments.Place(southern: true, american: false, saysFall: false)

func cards(_ date: Date, _ place: MixMoments.Place) -> [String] {
    MixMoments.seasonCards(on: date, place: place, calendar: cal).map(\.key)
}

// MARK: - Tests

func testThanksgiving() {
    let expected = [2024: 28, 2025: 27, 2026: 26, 2027: 25, 2028: 23]
    for (year, d) in expected {
        let got = MixMoments.thanksgivingDay(year: year, calendar: cal)
        check(got == d, "Thanksgiving \(year): \(got), want Nov \(d)")
    }
}

func testSeasonWindows() {
    let table: [(Date, MixMoments.Place, [String])] = [
        (day(2026, 12, 15), us, ["christmas", "winter"]),
        (day(2026, 11, 22), us, ["fall"]),
        (day(2026, 11, 23), us, ["thanksgiving", "fall"]),
        (day(2026, 11, 26), us, ["thanksgiving", "fall"]),
        (day(2026, 11, 27), us, ["christmas", "fall"]),
        (day(2026, 11, 27), uk, ["fall"]),
        (day(2026, 12, 1), uk, ["christmas", "winter"]),
        (day(2026, 12, 26), us, ["christmas", "winter"]),
        (day(2026, 12, 27), us, ["newyear", "winter"]),
        (day(2027, 1, 1), us, ["newyear", "winter"]),
        (day(2027, 1, 2), us, ["winter"]),
        (day(2027, 2, 6), us, ["winter"]),
        (day(2027, 2, 7), us, ["valentines", "winter"]),
        (day(2027, 2, 14), uk, ["valentines", "winter"]),
        (day(2027, 2, 15), us, ["winter"]),
        (day(2027, 3, 1), us, ["spring"]),
        (day(2027, 6, 30), us, ["summer"]),
        (day(2027, 7, 4), us, ["july4", "summer"]),
        (day(2027, 7, 4), uk, ["summer"]),
        (day(2027, 7, 5), us, ["summer"]),
        (day(2027, 10, 16), us, ["fall"]),
        (day(2027, 10, 17), uk, ["halloween", "fall"]),
        (day(2027, 10, 31), us, ["halloween", "fall"]),
        (day(2027, 11, 1), us, ["fall"]),
        (day(2026, 12, 15), au, ["christmas", "summer"]),
        (day(2027, 7, 1), au, ["winter"]),
        (day(2026, 10, 20), au, ["halloween", "spring"]),
        (day(2027, 4, 10), au, ["fall"]),
    ]
    for (date, place, want) in table {
        let got = cards(date, place)
        check(got == want, "\(cal.dateComponents([.year, .month, .day], from: date)) \(place): \(got), want \(want)")
    }
    let fallUS = MixMoments.season(on: day(2027, 10, 1), place: us, calendar: cal)
    let fallUK = MixMoments.season(on: day(2027, 10, 1), place: uk, calendar: cal)
    check(fallUS.title == "Fall Mix" && fallUS.coverTitle == "Fall", "US fall: \(fallUS.title)")
    check(fallUK.title == "Autumn Mix" && fallUK.coverTitle == "Autumn", "UK fall: \(fallUK.title)")
    check(MixMoments.christmas.id == "mfy.season.christmas", "christmas id \(MixMoments.christmas.id)")
}

func testPlace() {
    let south = MixMoments.Place.current(latitude: -33.9, timeZone: newYork, region: "US")
    check(south.southern && south.american, "latitude wins over the time zone: \(south)")
    let sydney = MixMoments.Place.current(
        latitude: nil, timeZone: TimeZone(identifier: "Australia/Sydney")!, region: "AU")
    check(sydney.southern && !sydney.saysFall && !sydney.american, "Sydney: \(sydney)")
    let london = MixMoments.Place.current(
        latitude: nil, timeZone: TimeZone(identifier: "Europe/London")!, region: "GB")
    check(!london.southern && !london.saysFall, "London: \(london)")
    let toronto = MixMoments.Place.current(
        latitude: nil, timeZone: TimeZone(identifier: "America/Toronto")!, region: "CA")
    check(toronto.saysFall && !toronto.american, "Toronto: \(toronto)")
    let noRegion = MixMoments.Place.current(
        latitude: nil, timeZone: TimeZone(identifier: "America/Chicago")!, region: nil)
    check(noRegion.saysFall && !noRegion.southern, "Chicago, no region: \(noRegion)")
    check(MixMoments.Place.southernZone("America/Argentina/Buenos_Aires"), "Buenos Aires is south")
    check(!MixMoments.Place.southernZone("America/Denver"), "Denver is north")
}

func testChristmasInSeason() {
    func inSeason(_ date: Date, _ place: MixMoments.Place) -> Bool {
        MixMoments.christmasInSeason(on: date, place: place, calendar: cal)
    }
    check(inSeason(day(2026, 12, 15), uk), "Dec 15")
    check(inSeason(day(2027, 1, 6), uk), "Epiphany")
    check(!inSeason(day(2027, 1, 7), us), "Jan 7")
    check(!inSeason(day(2027, 7, 4), us), "July")
    check(inSeason(day(2026, 11, 27), us), "US, day after Thanksgiving")
    check(!inSeason(day(2026, 11, 26), us), "US, Thanksgiving itself")
    check(!inSeason(day(2026, 11, 27), uk), "UK, late November")
}

func testWeatherCards() {
    func key(_ sky: WeatherReading.Sky, _ celsius: Double, day: Bool = true) -> String {
        MixMoments.weather(WeatherReading(sky: sky, celsius: celsius, isDaylight: day, at: Date())).key
    }
    check(key(.storm, 35) == "storm.day", "storm beats heat")
    check(key(.snow, -10, day: false) == "snow.night", "snow beats cold")
    check(key(.rain, 31) == "rain.day", "rain beats heat")
    check(key(.clear, 31) == "heat", "31°C clear is a heat wave")
    check(key(.clear, 29) == "sunny", "29°C clear is just sunny")
    check(key(.clear, -5, day: false) == "cold", "-5°C is a cold snap")
    check(key(.frigid, 2) == "cold", "WeatherKit frigid")
    check(key(.hot, 25) == "heat", "WeatherKit hot")
    check(key(.fog, 10, day: false) == "fog.night", "fog at night")
    check(key(.wind, 10) == "wind.day", "wind")
    check(key(.clear, 20, day: false) == "clear", "clear night")
    check(key(.partlyCloudy, 18) == "sunny", "partly cloudy day")
    check(key(.cloudy, 15) == "cloudy.day", "cloudy day")
    check(key(.cloudy, 15, day: false) == "cloudy.night", "cloudy night")

    let rainy = MixMoments.weather(WeatherReading(sky: .rain, celsius: 12, isDaylight: false, at: Date()))
    check(rainy.id == "mfy.weather.rain.night" && rainy.title == "Rainy Night Mix", "rainy night: \(rainy.id)")
    check(MixMoment.shelf(of: rainy.id) == .weather, "weather shelf id")
    check(MixMoment.shelf(of: "mfy.season.christmas") == .season, "season shelf id")
    check(MixMoment.shelf(of: "daily-1") == nil, "daily isn't a moment")
    check(MixMoment.shelf(of: "mfy.daypart.morning") == nil, "daypart isn't a moment")

    let skies: [WeatherReading.Sky] = [.storm, .snow, .rain, .fog, .wind, .hot, .frigid, .clear,
                                       .partlyCloudy, .cloudy]
    for sky in skies {
        for daylight in [true, false] {
            let moment = MixMoments.weather(WeatherReading(sky: sky, celsius: 15, isDaylight: daylight, at: Date()))
            guard case .taste(let taste, _) = moment.recipe else {
                check(false, "\(moment.key) should be built from a taste")
                continue
            }
            check(taste.energy.lowerBound >= 0 && taste.energy.upperBound <= 1, "\(moment.key) energy")
            check(!taste.titleBoost.isEmpty && taste.cueWeight > 1.4, "\(moment.key) cues")
            check(moment.title.hasSuffix(" Mix") && !moment.coverTitle.isEmpty, "\(moment.key) title")
        }
    }
}

func testChristmasMatching() {
    let cues = HolidayCues.christmas
    let yes: [(String, String, String)] = [
        ("Last Christmas", "Make It Big", "Pop"),
        ("All I Want for Christmas Is You", "Merry Christmas", "Pop"),
        ("Jingle Bell Rock", "Single", "Rock"),
        ("Feliz Navidad", "José Feliciano", "Latin"),
        ("Santa Baby", "Something", "Jazz"),
        ("Here Comes Santa Claus (Right Down Santa Claus Lane)", "Hits", ""),
        ("Sleigh Ride", "Hits", ""),
        ("Let It Snow! Let It Snow! Let It Snow!", "Hits", ""),
        ("Winter Wonderland", "Hits", ""),
        ("O Holy Night", "Hymns", ""),
        ("The Little Drummer Boy", "Hits", ""),
        ("Rudolph the Red-Nosed Reindeer", "Hits", ""),
        ("Baby, It's Cold Outside", "Duets", ""),
        ("Fairytale of New York", "If I Should Fall from Grace with God", "Folk"),
        ("Wonderful Christmastime", "Single", ""),
        ("Happy Xmas (War Is Over)", "Single", ""),
        ("Mele Kalikimaka", "Hits", ""),
        ("Carol of the Bells", "Hits", ""),
        ("Hark! The Herald Angels Sing", "Hymns", ""),
        ("Noël Nouvelet", "Chants", ""),
        ("Linus and Lucy", "A Charlie Brown Christmas", "Jazz"),
        ("Underneath the Tree", "Wrapped in Red", "Holiday"),
        ("Dance of the Sugar Plum Fairy", "The Nutcracker", "Classical"),
        ("Santa Tell Me", "Single", "Pop"),
        ("Hey Santa!", "Single", "Pop"),
        ("Snowman", "Everyday Is Christmas", "Pop"),
        ("Santa's Coming for Us", "Single", "Pop"),
        ("Skating", "Holiday Classics", "Jazz"),
    ]
    for (title, album, genre) in yes {
        check(cues.matches(title: title, album: album, genre: genre), "should be Christmas: \(title) / \(album)")
    }
    let no: [(String, String, String)] = [
        ("Santa Monica", "Sparkle and Fade", "Rock"),
        ("Santa Fe", "Hits", "Rock"),
        ("Holiday", "Madonna", "Pop"),
        ("Holiday", "American Idiot", "Punk"),
        ("Joy to the World", "Naturally", "Rock"),
        ("Snow (Hey Oh)", "Stadium Arcadium", "Rock"),
        ("Snowman", "This Is Acting", "Pop"),
        ("Carol", "Chuck Berry Is on Top", "Rock"),
        ("Holly Holy", "Hits", "Pop"),
        ("This Is Halloween", "The Nightmare Before Christmas", "Soundtrack"),
        ("Winter Song", "Kaleidoscope Heart", "Pop"),
        ("December", "Hits", "Rock"),
        ("Summer Holiday", "Summer Holiday", "Pop"),
    ]
    for (title, album, genre) in no {
        check(!cues.matches(title: title, album: album, genre: genre), "shouldn't be Christmas: \(title) / \(album)")
    }
    // Artist names never count: Buddy Holly isn't a holly.
    check(!cues.matches(song("b1", "Peggy Sue", artist: "Buddy Holly", album: "Buddy Holly", genre: "Rock")),
          "Buddy Holly isn't Christmas")
}

func testHalloweenMatching() {
    let cues = HolidayCues.halloween
    let yes: [(String, String, String)] = [
        ("Thriller", "Thriller", "Pop"),
        ("Monster Mash", "Hits", ""),
        ("Ghostbusters", "Ghostbusters", "Pop"),
        ("Somebody's Watching Me", "Somebody's Watching Me", "Pop"),
        ("Werewolves of London", "Excitable Boy", "Rock"),
        ("This Is Halloween", "The Nightmare Before Christmas", "Soundtrack"),
        ("Time Warp", "The Rocky Horror Picture Show", "Soundtrack"),
        ("Zombie", "No Need to Argue", "Rock"),
        ("I Put a Spell on You", "Hits", "Blues"),
        ("Dead Man's Party", "Dead Man's Party", "Rock"),
        ("Season of the Witch", "Sunshine Superman", "Folk"),
        ("Anything", "Spooky Tunes", ""),
        ("Anything", "Whatever", "Halloween"),
    ]
    for (title, album, genre) in yes {
        check(cues.matches(title: title, album: album, genre: genre), "should be Halloween: \(title) / \(album)")
    }
    let no: [(String, String, String)] = [
        ("Billie Jean", "Thriller", "Pop"),
        ("Beat It", "Thriller", "Pop"),
        ("Creep", "Pablo Honey", "Rock"),
        ("Clocks", "A Rush of Blood to the Head", "Rock"),
        ("Magic", "Ghost Stories", "Pop"),
    ]
    for (title, album, genre) in no {
        check(!cues.matches(title: title, album: album, genre: genre), "shouldn't be Halloween: \(title) / \(album)")
    }
}

func testSitsOut() {
    let carol = song("x1", "Jingle Bells", genre: "Pop")
    let plain = song("x2", "Mr. Brightside", genre: "Rock")
    check(MixMoments.sitsOut(carol, christmasInSeason: false), "carol sits out in July")
    check(!MixMoments.sitsOut(carol, christmasInSeason: true), "carol plays in December")
    check(!MixMoments.sitsOut(plain, christmasInSeason: false), "a normal song never sits out")
}

func testPickHoliday() {
    var pool: [Song] = []
    for (i, artist) in ["Bing", "Ella", "Nat", "Frank"].enumerated() {
        pool.append(song("sn\(i)", i == 0 ? "Silent Night (Remastered 2011)" : "Silent Night",
                         artist: artist, genre: "Holiday"))
    }
    for a in 0..<10 {
        for t in 0..<3 {
            pool.append(song("c\(a)-\(t)", "Carol \(a) Number \(t) Christmas", artist: "Artist\(a)",
                             genre: "Holiday"))
        }
    }
    check(MixMoments.titleKey(pool[0]) == MixMoments.titleKey(pool[1]), "remaster shares a title")

    for seed in 1...20 {
        let dice = Dice(UInt64(seed))
        let picked = MixMoments.pickHoliday(pool, excluded: ["c0-0"], count: 20, random: dice.next)
        check(picked.count == 20, "seed \(seed): \(picked.count) songs")
        let silent = picked.filter { $0.title.hasPrefix("Silent Night") }.count
        check(silent <= 1, "seed \(seed): \(silent) Silent Nights")
        var perArtist: [String: Int] = [:]
        for s in picked { perArtist[s.artist ?? "", default: 0] += 1 }
        check(perArtist.values.allSatisfy { $0 <= 3 }, "seed \(seed): artist cap \(perArtist)")
        check(!picked.contains { $0.id == "c0-0" }, "seed \(seed): excluded song came back")
        check(Set(picked.map(\.id)).count == picked.count, "seed \(seed): duplicates")
    }

    // A song they've played and starred turns up far more than one they haven't.
    var crowd: [Song] = (0..<40).map { song("p\($0)", "Song \($0) Christmas", artist: "A\($0)", genre: "Holiday") }
    crowd.append(song("loved", "Loved Christmas", artist: "Loved", genre: "Holiday",
                      extra: ["playCount": 25, "starred": "2025-12-01T00:00:00Z"]))
    crowd.append(song("plain", "Plain Christmas", artist: "Plain", genre: "Holiday"))
    var loved = 0, plain = 0
    let dice = Dice(7)
    for _ in 0..<400 {
        let picked = MixMoments.pickHoliday(crowd, excluded: [], count: 8, random: dice.next)
        if picked.contains(where: { $0.id == "loved" }) { loved += 1 }
        if picked.contains(where: { $0.id == "plain" }) { plain += 1 }
    }
    check(loved > plain * 2, "familiar song \(loved)× vs unfamiliar \(plain)×")
}

func testSeasonTasteSteersPicker() {
    let moment = MixMoments.weather(WeatherReading(sky: .rain, celsius: 12, isDaylight: true, at: Date()))
    guard case .taste(let taste, let station) = moment.recipe else {
        check(false, "rainy day should be built from a taste")
        return
    }
    check(station == .chill, "rainy day leans on Chill's skips: \(String(describing: station))")

    let hay = { (title: String) in VibeEngine.Haystack(text: title).hasAny(taste.titleBoost) }
    check(hay("November Rain"), "November Rain is a rainy-day title")
    check(hay("Raindrops Keep Fallin' on My Head"), "Raindrops prefix")
    check(!hay("Train in Vain"), "train isn't rain")

    let sunny = MixMoments.weather(WeatherReading(sky: .clear, celsius: 22, isDaylight: true, at: Date()))
    let night = MixMoments.weather(WeatherReading(sky: .clear, celsius: 12, isDaylight: false, at: Date()))
    let snowy = MixMoments.weather(WeatherReading(sky: .snow, celsius: -1, isDaylight: true, at: Date()))
    func cues(_ m: MixMoment) -> [String] {
        if case .taste(let t, _) = m.recipe { return t.titleBoost }
        return []
    }
    check(VibeEngine.Haystack(text: "Here Comes the Sun").hasAny(cues(sunny)), "sunny: Here Comes the Sun")
    check(VibeEngine.Haystack(text: "Let It Snow").hasAny(cues(snowy)), "snow day: Let It Snow")
    check(VibeEngine.Haystack(text: "Stars").hasAny(cues(night)), "clear night: Stars")
    check(!VibeEngine.Haystack(text: "Start Me Up").hasAny(cues(night)), "clear night: start isn't star")

    // Cue titles get picked well above their share of the candidates.
    var candidates: [VibeEngine.Candidate] = []
    let rainTitles = ["Rain", "November Rain", "Raindrops", "Rainy Day Woman", "Umbrella",
                      "Here Comes the Rain Again", "Grey Morning", "Clouds", "Windowpane",
                      "Downpour", "Stay In", "Rainfall"]
    for i in 0..<48 {
        candidates.append(VibeEngine.Candidate(
            song: song("n\(i)", "Ordinary Song \(i)", artist: "Folk\(i % 12)", genre: "Folk", duration: 230),
            source: .seedTop))
    }
    for (i, title) in rainTitles.enumerated() {
        candidates.append(VibeEngine.Candidate(
            song: song("r\(i)", title, artist: "Folk\(i % 12)", genre: "Folk", duration: 230),
            source: .seedTop))
    }
    var cuePicks = 0, total = 0
    let dice = Dice(42)
    for _ in 0..<60 {
        let picked = VibeEngine.pickConnected(
            spec: taste, candidates: candidates, lanes: nil, excluded: [], count: 20, random: dice.next)
        total += picked.count
        cuePicks += picked.filter { $0.id.hasPrefix("r") }.count
    }
    let share = Double(cuePicks) / Double(max(total, 1))
    check(total > 0, "rainy taste picked nothing")
    check(share > 0.32, "rain titles were \(Int(share * 100))% of picks (20% of candidates)")
}

func testShelfOrderNames() {
    // Every season card has a name, a cover word and two colours.
    let all = [MixMoments.christmas, MixMoments.halloween, MixMoments.newYear, MixMoments.valentines,
               MixMoments.thanksgiving, MixMoments.independenceDay, MixMoments.winter,
               MixMoments.spring, MixMoments.summer, MixMoments.fall(saysFall: true)]
    check(Set(all.map(\.id)).count == all.count, "season ids are unique")
    for m in all {
        check(m.title.hasSuffix(" Mix") && !m.coverTitle.isEmpty && m.colors.count == 2,
              "\(m.key) naming")
        check(m.shelf == .season, "\(m.key) shelf")
    }
}

@main
struct MixMomentsTests {
    static func main() {
        testThanksgiving()
        testSeasonWindows()
        testPlace()
        testChristmasInSeason()
        testWeatherCards()
        testChristmasMatching()
        testHalloweenMatching()
        testSitsOut()
        testPickHoliday()
        testSeasonTasteSteersPicker()
        testShelfOrderNames()
        if failures > 0 {
            fputs("\(failures) failure(s)\n", stderr)
            exit(1)
        }
        print("mix moments tests passed")
    }
}
