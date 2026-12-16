import Foundation

// MARK: - Moment

/// One season or weather card on the Made for you shelf.
struct MixMoment {
    enum Shelf: String, CaseIterable {
        case season, weather

        var prefix: String { "mfy.\(rawValue)." }
    }

    enum Recipe {
        /// Built like the time-of-day card — the listener's own artists, held
        /// to `taste` — plus songs from anywhere in the library whose titles
        /// fit. `station` lends its skips and kept songs, when it has any.
        case taste(VibeEngine.Taste, station: MoodVibe?)
        /// Built only from songs about the holiday.
        case holiday(HolidayCues)
    }

    let shelf: Shelf
    /// "christmas", "rain.night"
    let key: String
    let title: String
    let subtitle: String
    /// The big word on the cover ("Christmas", "Rainy Day").
    let coverTitle: String
    let colors: [String]
    let recipe: Recipe

    var id: String { shelf.prefix + key }

    /// Which of the two cards a shelf id is, if either.
    static func shelf(of id: String) -> Shelf? {
        Shelf.allCases.first { id.hasPrefix($0.prefix) }
    }
}

/// Weather where the listener is, boiled down to what picks a card.
struct WeatherReading: Codable, Equatable {
    enum Sky: String, Codable {
        case storm, snow, rain, fog, wind, hot, frigid, clear, partlyCloudy, cloudy
    }

    var sky: Sky
    var celsius: Double
    var isDaylight: Bool
    var at: Date
}

/// Made for you's season and weather cards: which ones today's date and the
/// sky outside call for, and what each is built from.
///
/// - Season: a holiday when one is near (Christmas, New Year's, Valentine's,
///   Halloween; Thanksgiving and the Fourth of July in the US), otherwise
///   winter, spring, summer or fall for the listener's hemisphere.
/// - Weather: storms, snow, rain, heat, cold, fog, wind, or just the sky —
///   sunny, a clear night, clouds.
///
/// Christmas and Halloween are made only of songs about them (`HolidayCues`).
/// The rest are built like the time-of-day card, steered by a taste of their
/// own. No clock, location or network in here, so it can all be tested.
enum MixMoments {}

// MARK: - Where and when

extension MixMoments {
    /// Where the listener is, as far as the calendar cares.
    struct Place: Equatable {
        /// Seasons run the other way (Australia, Argentina, South Africa…).
        var southern: Bool
        /// Thanksgiving, the Fourth of July, Christmas from the day after Thanksgiving.
        var american: Bool
        /// "Fall" rather than "Autumn".
        var saysFall: Bool

        /// The hemisphere from the last place weather was read for when
        /// there is one, else from the time zone; holidays and wording from
        /// the phone's region.
        static func current(
            latitude: Double? = nil,
            timeZone: TimeZone = .current,
            region: String? = Locale.current.region?.identifier
        ) -> Place {
            let region = region?.uppercased()
            return Place(
                southern: latitude.map { $0 < 0 } ?? southernZone(timeZone.identifier),
                american: region == "US",
                saysFall: region.map { $0 == "US" || $0 == "CA" }
                    ?? timeZone.identifier.hasPrefix("America/"))
        }

        static func southernZone(_ id: String) -> Bool {
            if id.hasPrefix("Australia/") || id.hasPrefix("Antarctica/")
                || id.hasPrefix("America/Argentina/") {
                return true
            }
            return southernZones.contains(id)
        }

        private static let southernZones: Set<String> = [
            "Pacific/Auckland", "Pacific/Chatham", "Pacific/Fiji", "Pacific/Tongatapu",
            "Pacific/Apia", "Pacific/Noumea", "Pacific/Tahiti", "Pacific/Port_Moresby",
            "America/Santiago", "America/Punta_Arenas", "America/Montevideo",
            "America/Asuncion", "America/Sao_Paulo", "America/Buenos_Aires",
            "America/La_Paz", "America/Lima", "Atlantic/Stanley",
            "Africa/Johannesburg", "Africa/Maputo", "Africa/Windhoek", "Africa/Gaborone",
            "Africa/Harare", "Africa/Lusaka", "Africa/Maseru", "Africa/Mbabane",
            "Africa/Blantyre", "Africa/Lubumbashi",
            "Indian/Mauritius", "Indian/Reunion", "Indian/Antananarivo",
        ]
    }

    /// Gregorian in the listener's time zone: holidays are Gregorian dates
    /// whatever calendar the phone displays.
    static func calendar(_ timeZone: TimeZone = .current) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// US Thanksgiving: the fourth Thursday of November (day of the month).
    static func thanksgivingDay(year: Int, calendar: Calendar) -> Int {
        guard let first = calendar.date(from: DateComponents(year: year, month: 11, day: 1))
        else { return 26 }
        let weekday = calendar.component(.weekday, from: first) // 1 Sunday … 5 Thursday
        return 1 + (5 - weekday + 7) % 7 + 21
    }

    /// Christmas songs belong in mixes from the day the Christmas card comes
    /// back through Epiphany (January 6). The rest of the year they sit out
    /// of every automatic mix, so July's Daily Mix doesn't play Jingle Bells.
    static func christmasInSeason(on date: Date, place: Place, calendar: Calendar = calendar()) -> Bool {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = day.year, let month = day.month, let d = day.day else { return false }
        switch month {
        case 1: return d <= 6
        case 11: return place.american && d > thanksgivingDay(year: year, calendar: calendar)
        case 12: return true
        default: return false
        }
    }

    /// Out of season, a Christmas song sits out.
    static func sitsOut(_ song: Song, christmasInSeason: Bool) -> Bool {
        !christmasInSeason && HolidayCues.christmas.matches(song)
    }
}

// MARK: - Season cards

extension MixMoments {
    /// The season cards to try on `date`, best first: today's holiday when
    /// there is one, then the season to fall back on when the library can't
    /// fill the holiday.
    static func seasonCards(on date: Date, place: Place, calendar: Calendar = calendar()) -> [MixMoment] {
        var cards: [MixMoment] = []
        if let holiday = holiday(on: date, place: place, calendar: calendar) {
            cards.append(holiday)
        }
        cards.append(season(on: date, place: place, calendar: calendar))
        return cards
    }

    static func holiday(on date: Date, place: Place, calendar: Calendar = calendar()) -> MixMoment? {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = day.year, let month = day.month, let d = day.day else { return nil }
        switch month {
        case 1:
            return d == 1 ? newYear : nil
        case 2:
            return (7...14).contains(d) ? valentines : nil
        case 7:
            return place.american && d <= 4 ? independenceDay : nil
        case 10:
            return d >= 17 ? halloween : nil
        case 11:
            guard place.american else { return nil }
            let thanks = thanksgivingDay(year: year, calendar: calendar)
            if (thanks - 3...thanks).contains(d) { return thanksgiving }
            return d > thanks ? christmas : nil
        case 12:
            return d <= 26 ? christmas : newYear
        default:
            return nil
        }
    }

    /// Meteorological seasons (whole months), flipped south of the equator.
    static func season(on date: Date, place: Place, calendar: Calendar = calendar()) -> MixMoment {
        let month = calendar.component(.month, from: date)
        // The month as the northern hemisphere has it.
        switch (month + (place.southern ? 6 : 0) - 1) % 12 + 1 {
        case 12, 1, 2: return winter
        case 3, 4, 5: return spring
        case 6, 7, 8: return summer
        default: return fall(saysFall: place.saysFall)
        }
    }

    static let christmas = MixMoment(
        shelf: .season, key: "christmas",
        title: "Christmas Mix", subtitle: "Deck the halls", coverTitle: "Christmas",
        colors: ["#C1121F", "#1B4332"],
        recipe: .holiday(.christmas))

    static let halloween = MixMoment(
        shelf: .season, key: "halloween",
        title: "Halloween Mix", subtitle: "Something wicked", coverTitle: "Halloween",
        colors: ["#F77F00", "#1A1A2E"],
        recipe: .holiday(.halloween))

    static let newYear = MixMoment(
        shelf: .season, key: "newyear",
        title: "New Year's Mix", subtitle: "Ring it in", coverTitle: "New Year's",
        colors: ["#D4AF37", "#14213D"],
        recipe: .taste(taste(
            prefer: ["Pop", "Dance", "Hip-Hop", "Electronic", "Funk", "Soul", "R&B", "Latin",
                     "Rock", "Indie"],
            avoid: ["Classical", "Ambient", "Soundtrack"],
            energy: 0.52...0.95,
            cues: ["new year", "auld lang syne", "midnight", "countdown", "celebrat*", "party",
                   "tonight", "champagne", "toast", "cheers", "fireworks", "resolution*", "1999",
                   "dance", "dancing", "good time", "all night", "last night", "this year",
                   "fresh start"],
            avoidCues: ["lullaby", "sleep*", "funeral"],
            moods: ["party", "energetic", "happy", "upbeat", "celebratory", "danceable",
                    "euphoric", "fun"],
            moodAvoid: ["sad", "melancholic", "melancholy", "sleepy", "calm"],
            cueWeight: 2.0), station: .hype))

    static let valentines = MixMoment(
        shelf: .season, key: "valentines",
        title: "Valentine's Mix", subtitle: "Love songs, on purpose", coverTitle: "Valentine's",
        colors: ["#E5383B", "#590D22"],
        recipe: .taste(taste(
            prefer: ["R&B", "Soul", "Pop", "Jazz", "Indie", "Folk", "Country", "Latin"],
            avoid: ["Metal", "Punk"],
            energy: 0.15...0.68,
            vocals: .lyrical,
            cues: ["love", "lover", "loving", "in love", "heart", "kiss", "kisses", "kissing",
                   "baby", "darling", "honey", "sweetheart", "valentine*", "forever", "romance",
                   "romantic", "be mine", "my girl", "only you", "you and me", "cupid", "crush",
                   "adore", "tender", "sugar", "beautiful", "marry", "wedding", "always",
                   "together", "slow dance", "dance with me", "hold me", "need you", "want you",
                   "my love", "amor", "amour"],
            avoidCues: ["goodbye", "broken", "breakup", "break up", "cry", "crying", "tears",
                        "lonely", "hurt", "heartbreak", "heartache", "funeral", "leaving",
                        "regret", "hate", "cheat*", "ex"],
            moods: ["romantic", "sensual", "love", "tender", "warm", "dreamy", "happy"],
            moodAvoid: ["aggressive", "angry", "dark", "sad"],
            cueWeight: 2.6), station: nil))

    static let thanksgiving = MixMoment(
        shelf: .season, key: "thanksgiving",
        title: "Thanksgiving Mix", subtitle: "Something for the table", coverTitle: "Thanksgiving",
        colors: ["#BC6C25", "#3A2E1F"],
        recipe: .taste(taste(
            prefer: ["Folk", "Country", "Soul", "R&B", "Indie", "Jazz", "Funk", "Blues", "Pop"],
            avoid: ["Metal", "Punk"],
            energy: 0.22...0.64,
            cues: ["thank*", "grateful", "gratitude", "blessed", "blessing*", "home",
                   "homeward", "family", "together", "harvest", "table", "kitchen", "dinner",
                   "feast", "gather*", "friends", "november", "autumn", "pie", "turkey",
                   "hometown", "grandma*", "mama", "home again"],
            avoidCues: ["party", "club", "banger", "turn up"],
            moods: ["warm", "happy", "mellow", "relaxed", "uplifting", "peaceful", "nostalgic"],
            moodAvoid: ["aggressive", "angry", "dark"]), station: .chill))

    static let independenceDay = MixMoment(
        shelf: .season, key: "july4",
        title: "Fourth of July Mix", subtitle: "Cookouts and fireworks", coverTitle: "Fourth of July",
        colors: ["#3A86FF", "#9D0208"],
        recipe: .taste(taste(
            prefer: ["Rock", "Country", "Pop", "Hip-Hop", "Funk", "Soul", "Indie", "Alternative"],
            avoid: ["Classical", "Ambient"],
            energy: 0.48...0.92,
            cues: ["america*", "usa", "u.s.a", "united states", "freedom", "independence",
                   "liberty", "fireworks", "firework", "fourth of july", "4th of july", "july",
                   "red white", "stars and stripes", "flag", "parade", "hometown", "small town",
                   "summer*", "barbecue", "bbq", "cookout", "sparkler*", "celebrat*",
                   "born in the u", "route 66"],
            avoidCues: ["winter", "snow", "cold", "december"],
            moods: ["happy", "upbeat", "energetic", "party", "uplifting", "celebratory", "fun",
                    "patriotic"],
            moodAvoid: ["sad", "melancholic", "melancholy", "dark", "sleepy"]), station: .feelGood))

    static let winter = MixMoment(
        shelf: .season, key: "winter",
        title: "Winter Mix", subtitle: "For the cold months", coverTitle: "Winter",
        colors: ["#A8DADC", "#1D3557"],
        recipe: .taste(taste(
            prefer: ["Folk", "Indie", "Jazz", "Soul", "R&B", "Country", "Alternative", "Ambient",
                     "Classical"],
            avoid: ["Dance", "Metal", "Punk"],
            energy: 0.10...0.50,
            cues: ["winter*", "snow", "snowing", "snowfall", "snowflake*", "snowbound", "cold",
                   "colder", "ice", "icy", "frozen", "freeze", "freezing", "frost*", "december",
                   "january", "february", "fireplace", "firelight", "fireside", "blanket*",
                   "sweater*", "cozy", "hibernat*", "midwinter", "solstice", "northern",
                   "evergreen", "flannel"],
            avoidCues: ["summer*", "sunshine", "beach*", "heat", "party", "club", "banger"],
            moods: ["calm", "mellow", "melancholic", "melancholy", "dreamy", "warm", "peaceful",
                    "relaxed", "atmospheric", "cozy"],
            moodAvoid: ["party", "aggressive", "energetic"]), station: .chill))

    static let spring = MixMoment(
        shelf: .season, key: "spring",
        title: "Spring Mix", subtitle: "Windows open", coverTitle: "Spring",
        colors: ["#95D5B2", "#2D6A4F"],
        recipe: .taste(taste(
            prefer: ["Indie", "Pop", "Folk", "Soul", "Funk", "Reggae", "Alternative", "Country",
                     "R&B"],
            avoid: ["Metal", "Punk"],
            energy: 0.32...0.74,
            cues: ["spring", "springtime", "april", "bloom*", "blossom*", "flower*", "garden*",
                   "green", "grow*", "bird*", "butterfl*", "daisy", "daisies", "rose", "tulip*",
                   "lilac*", "meadow*", "sunshine", "morning", "fresh", "breeze", "honey", "bee",
                   "rainbow*", "awake", "easter"],
            avoidCues: ["winter", "snow", "cold", "december", "frozen"],
            moods: ["happy", "uplifting", "cheerful", "hopeful", "fresh", "bright", "upbeat",
                    "playful"],
            moodAvoid: ["dark", "aggressive", "angry", "sad"]), station: .feelGood))

    static let summer = MixMoment(
        shelf: .season, key: "summer",
        title: "Summer Mix", subtitle: "Long days, warm nights", coverTitle: "Summer",
        colors: ["#FFB703", "#C2410C"],
        recipe: .taste(taste(
            prefer: ["Pop", "Hip-Hop", "Dance", "Latin", "Reggae", "Funk", "Soul", "R&B", "Indie",
                     "Rock", "Electronic"],
            avoid: ["Classical", "Ambient", "Metal"],
            energy: 0.50...0.92,
            cues: ["summer*", "sun", "sunny", "sunshine", "sunset*", "sunburn*", "beach*",
                   "ocean", "sea", "waves", "surf*", "island*", "tropical", "palm*", "pool",
                   "poolside", "june", "july", "august", "hot", "heat", "california", "vacation",
                   "road trip", "boardwalk", "lemonade", "ice cream", "bikini", "barbecue",
                   "festival", "fireworks", "paradise", "coconut*", "margarita*", "cruisin*",
                   "convertible", "malibu", "miami", "hawaii*"],
            avoidCues: ["winter", "snow", "cold", "december", "frozen", "lullaby"],
            moods: ["happy", "upbeat", "party", "energetic", "danceable", "fun", "summer", "sunny",
                    "uplifting"],
            moodAvoid: ["sad", "melancholic", "melancholy", "dark", "sleepy"]), station: .feelGood))

    static func fall(saysFall: Bool) -> MixMoment {
        MixMoment(
            shelf: .season, key: "fall",
            title: saysFall ? "Fall Mix" : "Autumn Mix", subtitle: "Sweater weather",
            coverTitle: saysFall ? "Fall" : "Autumn",
            colors: ["#DDA15E", "#6F1D1B"],
            recipe: .taste(fallTaste, station: .chill))
    }

    private static let fallTaste = taste(
        prefer: ["Folk", "Indie", "Alternative", "Country", "Soul", "Jazz", "R&B", "Blues"],
        avoid: ["Dance", "Metal", "Punk"],
        energy: 0.15...0.55,
        cues: ["autumn", "fall", "falling leaves", "leaves", "leaf", "september", "october",
               "november", "harvest", "cider", "sweater*", "flannel", "golden", "amber", "rust*",
               "maple", "orchard*", "pumpkin*", "bonfire", "cozy", "harvest moon", "acorn*",
               "crisp", "chimney", "wool*", "back to school"],
        avoidCues: ["summer*", "beach*", "spring", "party", "club"],
        moods: ["mellow", "melancholic", "melancholy", "calm", "warm", "nostalgic", "dreamy",
                "bittersweet", "relaxed", "cozy"],
        moodAvoid: ["party", "aggressive", "energetic"])
}

// MARK: - Weather cards

extension MixMoments {
    enum WeatherKind: String {
        case storm, snow, rain, heat, cold, fog, wind, sunny, clearNight = "clear", cloudy
    }

    /// Storms beat snow beats rain; then heat or cold; then fog, wind, and
    /// whatever the sky's doing.
    static func weatherKind(_ reading: WeatherReading) -> WeatherKind {
        switch reading.sky {
        case .storm: return .storm
        case .snow: return .snow
        case .rain: return .rain
        default: break
        }
        if reading.sky == .hot || reading.celsius >= 30 { return .heat }
        if reading.sky == .frigid || reading.celsius <= -2 { return .cold }
        switch reading.sky {
        case .fog: return .fog
        case .wind: return .wind
        case .cloudy: return .cloudy
        default: return reading.isDaylight ? .sunny : .clearNight
        }
    }

    static func weather(_ reading: WeatherReading) -> MixMoment {
        let day = reading.isDaylight
        func card(_ key: String, _ title: String, _ subtitle: String, _ cover: String,
                  _ colors: [String], _ taste: VibeEngine.Taste, _ station: MoodVibe?) -> MixMoment {
            MixMoment(shelf: .weather, key: key, title: title, subtitle: subtitle,
                      coverTitle: cover, colors: colors, recipe: .taste(taste, station: station))
        }
        switch weatherKind(reading) {
        case .rain:
            return day
                ? card("rain.day", "Rainy Day Mix", "Rain on the window", "Rainy Day",
                       ["#5C7AEA", "#1B263B"], rain(night: false), .chill)
                : card("rain.night", "Rainy Night Mix", "Rain on the roof", "Rainy Night",
                       ["#3A4F9A", "#0D1321"], rain(night: true), .lateNight)
        case .storm:
            return day
                ? card("storm.day", "Stormy Day Mix", "Weather the storm", "Stormy Day",
                       ["#6C757D", "#212529"], storm(night: false), nil)
                : card("storm.night", "Stormy Night Mix", "Ride out the storm", "Stormy Night",
                       ["#495057", "#0B0C10"], storm(night: true), nil)
        case .snow:
            return day
                ? card("snow.day", "Snow Day Mix", "Stay in, it's coming down", "Snow Day",
                       ["#CDE7F0", "#3D5A80"], snow(night: false), .chill)
                : card("snow.night", "Snowy Night Mix", "Quiet streets, falling snow", "Snowy Night",
                       ["#8FB8DE", "#1B2A41"], snow(night: true), .lateNight)
        case .heat:
            return card("heat", "Heat Wave Mix", "Too hot to do much else", "Heat Wave",
                        ["#FF7B00", "#9D0208"], heat, .feelGood)
        case .cold:
            return card("cold", "Cold Snap Mix", "Bundle up", "Cold Snap",
                        ["#90E0EF", "#03045E"], cold, .chill)
        case .fog:
            return day
                ? card("fog.day", "Foggy Day Mix", "Soft edges, slow songs", "Foggy Day",
                       ["#ADB5BD", "#495057"], fog(night: false), .lateNight)
                : card("fog.night", "Foggy Night Mix", "Soft edges, slow songs", "Foggy Night",
                       ["#6C757D", "#1C1F24"], fog(night: true), .lateNight)
        case .wind:
            return day
                ? card("wind.day", "Windy Day Mix", "Hold onto your hat", "Windy Day",
                       ["#8ECAE6", "#219EBC"], wind(night: false), .feelGood)
                : card("wind.night", "Windy Night Mix", "Wind in the trees", "Windy Night",
                       ["#457B9D", "#1D3557"], wind(night: true), .chill)
        case .sunny:
            return card("sunny", "Sunny Day Mix", "Sun's out", "Sunny Day",
                        ["#FFD166", "#EF8354"], sunny, .feelGood)
        case .clearNight:
            return card("clear", "Clear Night Mix", "Under the stars", "Clear Night",
                        ["#3A0CA3", "#03071E"], clearNight, .lateNight)
        case .cloudy:
            return day
                ? card("cloudy.day", "Cloudy Day Mix", "Grey skies, easy songs", "Cloudy Day",
                       ["#8D99AE", "#2B2D42"], cloudy(night: false), .chill)
                : card("cloudy.night", "Cloudy Night Mix", "No stars tonight", "Cloudy Night",
                       ["#5C677D", "#141824"], cloudy(night: true), .lateNight)
        }
    }

    private static let rainCues = [
        "rain", "rainy", "raining", "rainfall", "raindrop*", "rainstorm", "drizzle", "showers",
        "umbrella*", "puddle*", "wet", "grey", "gray", "cloud*", "overcast", "window*", "pour*",
        "downpour", "monsoon", "storm", "thunder", "flood*", "weather", "soaked", "stay in",
    ]

    private static func rain(night: Bool) -> VibeEngine.Taste {
        taste(
            prefer: ["Indie", "Folk", "Jazz", "Soul", "R&B", "Alternative", "Ambient", "Blues"],
            avoid: ["Dance", "Metal", "Punk"],
            energy: night ? 0.06...0.44 : 0.10...0.48,
            cues: rainCues + (night ? ["night", "midnight", "late", "neon", "city lights",
                                       "streetlight*"] : []),
            avoidCues: ["sunshine", "sunny", "summer*", "beach*", "party", "club"],
            moods: ["melancholic", "melancholy", "calm", "mellow", "dreamy", "relaxed",
                    "atmospheric", "chill", "rainy"] + (night ? ["romantic"] : []),
            moodAvoid: ["party", "energetic", "aggressive"])
    }

    private static func storm(night: Bool) -> VibeEngine.Taste {
        taste(
            prefer: ["Rock", "Alternative", "Indie", "Blues", "Soul", "Electronic", "Metal",
                     "Soundtrack"],
            energy: night ? 0.24...0.74 : 0.30...0.82,
            cues: ["storm*", "thunder*", "lightning", "hurricane", "tornado", "twister", "tempest",
                   "rain", "flood*", "wind", "winds", "electric", "riders on the storm",
                   "shelter", "eye of the storm", "wild", "rage", "roar*", "dark clouds",
                   "black clouds"],
            avoidCues: ["sunshine", "sunny", "summer*", "beach*", "lullaby"],
            moods: ["dark", "intense", "dramatic", "powerful", "atmospheric", "epic", "melancholic",
                    "aggressive"],
            moodAvoid: ["happy", "cheerful", "party", "sleepy"])
    }

    private static func snow(night: Bool) -> VibeEngine.Taste {
        taste(
            prefer: ["Folk", "Indie", "Jazz", "Soul", "Ambient", "Classical", "Alternative",
                     "Country"],
            avoid: ["Dance", "Metal", "Punk"],
            energy: night ? 0.06...0.44 : 0.10...0.50,
            cues: ["snow*", "winter*", "white", "cold", "ice", "icy", "frozen", "freez*", "frost*",
                   "flake*", "blizzard", "sled*", "december", "january", "february", "fireplace",
                   "fireside", "warm", "blanket*", "cozy", "hot chocolate", "cocoa", "sweater*",
                   "mitten*", "quiet", "silent", "hush"]
                + (night ? ["night", "moon*", "stars"] : []),
            avoidCues: ["summer*", "sun", "sunshine", "beach*", "hot", "heat"],
            moods: ["calm", "peaceful", "dreamy", "warm", "mellow", "melancholic", "melancholy",
                    "atmospheric", "magical"],
            moodAvoid: ["party", "aggressive", "energetic"])
    }

    private static let heat = taste(
        prefer: ["Hip-Hop", "Latin", "Reggae", "Dance", "Pop", "Funk", "R&B", "Electronic"],
        avoid: ["Classical", "Ambient"],
        energy: 0.48...0.92,
        cues: ["hot", "heat", "heatwave", "heat wave", "summer*", "sun", "sunny", "sunshine",
               "sunburn*", "sweat*", "fire", "burn*", "fever", "temperature", "melt*", "blaz*",
               "scorch*", "july", "august", "pool", "poolside", "beach*", "ice cold", "lemonade",
               "tropical", "desert", "sahara", "miami", "steam*", "spicy", "sizzl*"],
        avoidCues: ["winter", "snow", "cold", "frozen", "december"],
        moods: ["energetic", "happy", "party", "danceable", "upbeat", "sensual", "summer"],
        moodAvoid: ["sad", "melancholic", "melancholy", "sleepy", "calm"])

    private static let cold = taste(
        prefer: ["Folk", "Indie", "Soul", "R&B", "Jazz", "Country", "Alternative", "Blues"],
        avoid: ["Dance", "Metal", "Punk"],
        energy: 0.12...0.50,
        cues: ["cold", "colder", "coldest", "freez*", "frozen", "ice", "icy", "frost*", "winter*",
               "chill", "chilly", "shiver*", "warm", "warmth", "fireplace", "fireside",
               "blanket*", "coat", "sweater*", "cozy", "hold me", "hot chocolate", "arctic",
               "polar", "below zero", "north*"],
        avoidCues: ["summer*", "sun", "sunshine", "beach*", "hot", "heat"],
        moods: ["calm", "mellow", "warm", "melancholic", "melancholy", "peaceful", "dreamy"],
        moodAvoid: ["party", "aggressive", "energetic"])

    private static func fog(night: Bool) -> VibeEngine.Taste {
        taste(
            prefer: ["Ambient", "Indie", "Jazz", "Folk", "Electronic", "Classical", "Alternative",
                     "Soundtrack"],
            avoid: ["Dance", "Metal", "Punk"],
            energy: night ? 0.04...0.38 : 0.05...0.42,
            cues: ["fog", "foggy", "mist", "misty", "mists", "haze", "hazy", "smoke", "smoky",
                   "cloud*", "grey", "gray", "blur*", "shadow*", "ghost*", "silent", "silence",
                   "dream*", "veil*", "vapor*", "vapour*", "hollow", "drift*", "pale", "dim",
                   "harbor", "harbour", "lighthouse"],
            avoidCues: ["sunshine", "sunny", "party", "club"],
            moods: ["atmospheric", "dreamy", "ambient", "calm", "ethereal", "mysterious",
                    "melancholic", "melancholy", "hypnotic"],
            moodAvoid: ["party", "energetic", "aggressive", "happy"])
    }

    private static func wind(night: Bool) -> VibeEngine.Taste {
        taste(
            prefer: ["Indie", "Folk", "Rock", "Alternative", "Pop", "Country", "Soul",
                     "Electronic"],
            energy: night ? 0.22...0.64 : 0.30...0.74,
            cues: ["wind", "winds", "windy", "breeze", "breezy", "blow", "blowing", "blowin",
                   "blown", "gust*", "gale", "kite*", "fly", "flying", "flight", "wings",
                   "feather*", "sail*", "whirlwind", "hurricane", "tornado", "leaves", "carry me"],
            avoidCues: ["lullaby"],
            moods: ["uplifting", "energetic", "free", "hopeful", "adventurous", "happy", "dreamy"],
            moodAvoid: ["sleepy"])
    }

    private static let sunny = taste(
        prefer: ["Pop", "Funk", "Soul", "Reggae", "Indie", "Dance", "Latin", "Country", "Rock"],
        avoid: ["Metal", "Classical", "Ambient", "Punk"],
        energy: 0.45...0.85,
        cues: ["sun", "sunny", "sunshine", "sunlight", "sunlit", "sunrise", "sunbeam*",
               "sunflower*", "summer*", "bright", "blue sky", "blue skies", "skies", "golden",
               "shine", "shining", "daylight", "beautiful day", "lovely day", "good day",
               "perfect day", "here comes the sun", "beach*", "drive", "driving", "windows down",
               "outside", "picnic", "warm"],
        avoidCues: ["rain", "rainy", "storm*", "midnight", "winter", "snow", "cold", "funeral",
                    "cry", "crying", "tears", "lonely"],
        moods: ["happy", "upbeat", "joyful", "cheerful", "uplifting", "sunny", "bright", "fun"],
        moodAvoid: ["sad", "melancholic", "melancholy", "dark", "angry"])

    private static let clearNight = taste(
        prefer: ["Jazz", "Soul", "R&B", "Indie", "Folk", "Ambient", "Electronic", "Alternative"],
        avoid: ["Dance", "Metal", "Punk"],
        energy: 0.08...0.46,
        cues: ["star", "stars", "starlight", "stardust", "starry", "starlit", "starman", "moon*",
               "night*", "midnight", "sky", "skies", "constellation*", "galax*", "cosmic",
               "cosmos", "space", "planet*", "orbit*", "satellite*", "astronaut*", "milky way",
               "shooting star", "comet*", "aurora", "venus", "saturn", "jupiter", "twinkl*",
               "glow*"],
        avoidCues: ["sunshine", "sunny", "summer*", "morning", "party", "club"],
        moods: ["calm", "dreamy", "romantic", "atmospheric", "peaceful", "mellow", "ethereal",
                "melancholic"],
        moodAvoid: ["party", "aggressive", "energetic"])

    private static func cloudy(night: Bool) -> VibeEngine.Taste {
        taste(
            prefer: ["Indie", "Alternative", "Folk", "Soul", "R&B", "Jazz", "Country", "Pop"],
            avoid: ["Dance", "Metal", "Punk"],
            energy: night ? 0.10...0.48 : 0.18...0.56,
            cues: ["cloud*", "grey", "gray", "overcast", "sky", "skies", "weather", "slow", "lazy",
                   "sunday", "coffee", "mellow", "drift*", "daydream*"]
                + (night ? ["night", "midnight", "late"] : []),
            avoidCues: ["party", "club", "banger"],
            moods: ["mellow", "calm", "melancholic", "melancholy", "relaxed", "dreamy", "chill"],
            moodAvoid: ["party", "aggressive"])
    }

    /// A season or weather taste. Cue words carry more of the mood here than
    /// in the stations: genre and energy can't tell a rainy song from a
    /// sunny one, and a title often can.
    static func taste(
        prefer: Set<String>,
        avoid: Set<String> = [],
        energy: ClosedRange<Double>,
        vocals: VibeEngine.Vocals = .either,
        cues: [String],
        avoidCues: [String] = [],
        moods: [String],
        moodAvoid: [String],
        cueWeight: Double = 2.2
    ) -> VibeEngine.Taste {
        VibeEngine.Taste(
            prefer: prefer,
            avoid: avoid,
            fetch: prefer.sorted(),
            energy: energy,
            vocals: vocals,
            titleBoost: cues,
            titleAvoid: avoidCues,
            moods: moods,
            moodAvoid: moodAvoid,
            durationBias: .none,
            cueWeight: cueWeight)
    }
}

// MARK: - Holiday songs

extension MixMoments {
    /// A holiday card from every song about the holiday. Ones this listener
    /// has played, starred or rated lead; one version of each song (one
    /// "Silent Night", not four); a few per artist; loose genre flow, since
    /// Christmas runs from Sinatra to Mariah.
    static func pickHoliday(
        _ pool: [Song],
        excluded: Set<String>,
        memory: ListenerMemory = .empty,
        count: Int,
        random: () -> Double = { Double.random(in: 0..<1) }
    ) -> [Song] {
        guard count > 0 else { return [] }
        var versions: [String: [(Song, Double)]] = [:]
        var seen = Set<String>()
        for song in pool
        where !excluded.contains(song.id) && !song.isPreview && !VibeEngine.isFiller(song) {
            guard seen.insert(song.id).inserted else { continue }
            let key = titleKey(song)
            versions[key, default: []].append((song, familiarity(song, memory: memory)))
        }
        var scored: [(Song, Double)] = []
        for key in versions.keys.sorted() {
            let options = versions[key, default: []].sorted { $0.0.id < $1.0.id }
            if let chosen = weightedChoice(options, random: random) { scored.append(chosen) }
        }
        let sampled = VibeEngine.weightedSample(
            scored, count: count, perArtist: max(3, count / 10), random: random)
        let weights = Dictionary(scored.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a })
        return VibeEngine.sequence(sampled, strictGenre: false, weights: weights)
    }

    /// How much this listener already loves a song: plays, stars and ratings
    /// on it, and their pull toward its artist and genre.
    static func familiarity(_ song: Song, memory: ListenerMemory) -> Double {
        var weight = 1.0
        let plays = song.playCount ?? 0
        if plays > 0 { weight *= 1 + min(1.5, 0.4 * log2(1 + Double(plays))) }
        if song.starred != nil { weight *= 1.6 }
        switch song.userRating ?? 0 {
        case 4...5: weight *= 1.4
        case 1...2: weight *= 0.3
        default: break
        }
        let genre = VibeEngine.normalizedGenre(song)
        weight *= memory.steer(genre: genre, artist: song.artistId)
        if memory.hasSignal {
            weight *= 0.75 + 0.5 * memory.affinity(genre: genre, artist: song.artistId)
        }
        return weight
    }

    /// "Silent Night (Remastered 2011)" and "Silent Night" are one song.
    static func titleKey(_ song: Song) -> String {
        var title = song.title.lowercased()
        for mark in [" (", " [", " - "] {
            if let range = title.range(of: mark) { title = String(title[..<range.lowerBound]) }
        }
        let key = String(title.filter { $0.isLetter || $0.isNumber })
        return key.isEmpty ? song.id : key
    }

    private static func weightedChoice<T>(_ items: [(T, Double)], random: () -> Double) -> (T, Double)? {
        let total = items.reduce(0.0) { $0 + max(0, $1.1) }
        guard total > 0 else { return items.first }
        var ticket = random() * total
        for item in items {
            ticket -= max(0, item.1)
            if ticket <= 0 { return item }
        }
        return items.last
    }
}

/// Recognizes songs about a holiday by their title, album and genre. Strict
/// on purpose: a Christmas card with "Santa Monica" in it, or a July mix
/// that drops a carol because "Joy to the World" was the Three Dog Night
/// one, is worse than a card that misses a song.
struct HolidayCues: Sendable {
    /// Whole words that mark a song in its title or album (lowercased, accents
    /// folded, apostrophes dropped: "Santa's" is "santas").
    let words: Set<String>
    /// Word beginnings ("christmas" catches "Christmastime").
    let prefixes: [String]
    /// Runs of whole words.
    let phrases: [String]
    /// Whether the album counts with the same cues. Yes for Christmas (a
    /// Christmas album is all Christmas); no for Halloween (every song on
    /// Thriller isn't spooky).
    let albumUsesTitleCues: Bool
    /// Words and phrases that mark every song on an album.
    let albumPhrases: [String]
    /// Genre tags (substrings) that mark every song in them.
    let genres: [String]
    /// A title with one of these is the other holiday's.
    let veto: Set<String>
    /// Words that, right after "santa", make it a place: Santa Monica, Santa Fe.
    let santaPlaces: Set<String>
    /// Searched on the server when the phone's library index isn't built yet.
    let searchTerms: [String]

    func matches(_ song: Song) -> Bool {
        matches(title: song.title, album: song.album ?? "", genre: song.genre ?? "")
    }

    func matches(title: String, album: String, genre: String) -> Bool {
        let titleWords = Words(title)
        if !veto.isDisjoint(with: titleWords.set) { return false }
        if !genre.isEmpty {
            let tag = genre.lowercased()
            if genres.contains(where: { tag.contains($0) }) { return true }
        }
        if hits(titleWords) { return true }
        guard !album.isEmpty else { return false }
        let albumWords = Words(album)
        if albumUsesTitleCues, hits(albumWords) { return true }
        return albumPhrases.contains(where: albumWords.has)
    }

    /// For the server: genre tags that mark the holiday.
    func isHolidayGenre(_ tag: String) -> Bool {
        let lower = tag.lowercased()
        return genres.contains { lower.contains($0) }
    }

    private func hits(_ text: Words) -> Bool {
        if !words.isDisjoint(with: text.set) { return true }
        if prefixes.contains(where: { stem in text.list.contains { $0.hasPrefix(stem) } }) {
            return true
        }
        if phrases.contains(where: text.has) { return true }
        // "Santa" is Santa Claus unless a place name follows it.
        for (i, word) in text.list.enumerated() where word == "santa" {
            let next = i + 1 < text.list.count ? text.list[i + 1] : ""
            if !santaPlaces.contains(next) { return true }
        }
        return false
    }

    /// Text as whole words: lowercased, accents folded, apostrophes dropped,
    /// everything else a space.
    struct Words {
        let list: [String]
        let set: Set<String>
        private let padded: String

        init(_ raw: String) {
            let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .lowercased()
            var cleaned = ""
            cleaned.reserveCapacity(folded.count)
            for ch in folded {
                if ch == "'" || ch == "\u{2019}" || ch == "\u{2018}" || ch == "`" { continue }
                cleaned.append(ch.isLetter || ch.isNumber ? ch : " ")
            }
            list = cleaned.split(separator: " ").map(String.init)
            set = Set(list)
            padded = " " + list.joined(separator: " ") + " "
        }

        /// A single word, or a run of whole words.
        func has(_ phrase: String) -> Bool {
            phrase.contains(" ") ? padded.contains(" \(phrase) ") : set.contains(phrase)
        }
    }

    static let christmas = HolidayCues(
        words: [
            "xmas", "noel", "navidad", "sleigh", "sleighs", "mistletoe", "reindeer", "reindeers",
            "rudolph", "nutcracker", "tannenbaum", "excelsis", "adeste", "bethlehem", "manger",
            "kalikimaka", "kringle", "gingerbread", "eggnog", "wenceslas", "carols", "caroling",
            "carolling", "carolers", "housetop", "nativity", "santas", "jingle", "sugarplum",
        ],
        prefixes: ["christmas", "weihnacht", "yule", "wassail", "navide", "kerstmis", "kerstfeest"],
        phrases: [
            "x mas", "santa claus", "saint nick", "st nick", "st nicholas", "saint nicholas",
            "silent night", "holy night", "drummer boy", "deck the hall", "deck the halls",
            "winter wonderland", "let it snow", "frosty the snowman", "carol of the bells",
            "silver bells", "candy cane", "candy canes", "chestnuts roasting", "north pole",
            "fa la la", "ho ho ho", "sugar plum", "fairytale of new york",
            "baby its cold outside", "bleak midwinter", "midnight clear", "hark the herald",
            "god rest ye", "we three kings", "all ye faithful", "angels we have heard",
            "most wonderful time of the year", "happy holidays", "home for the holidays",
            "seasons greetings", "holly and the ivy", "hear what i hear", "marys boy child",
            "feliz natal", "buon natale", "stille nacht", "o come o come emmanuel",
            "holly jolly",
        ],
        albumUsesTitleCues: true,
        albumPhrases: [
            "holiday album", "holiday collection", "holiday songs", "holiday classics",
            "holiday hits", "holiday wishes", "holiday cheer", "holiday magic", "holiday spirit",
            "holidays rule", "holiday music", "holiday favorites", "holiday favourites",
        ],
        genres: ["christmas", "xmas", "holiday", "weihnacht", "navidad", "noel"],
        veto: ["halloween"],
        santaPlaces: [
            "monica", "fe", "cruz", "barbara", "ana", "clara", "rosa", "maria", "marta",
            "teresa", "lucia", "catalina", "cecilia", "muerte", "esmeralda", "eulalia", "elena",
            "isabel", "ines", "sofia", "paula", "anita", "rita", "fes",
        ],
        searchTerms: [
            "christmas", "xmas", "santa", "jingle", "noel", "navidad", "sleigh", "holiday",
            "reindeer", "mistletoe", "silent night",
        ])

    static let halloween = HolidayCues(
        words: [
            "halloween", "spooky", "ghoul", "ghouls", "goblin", "goblins", "dracula", "boogeyman",
            "bogeyman", "boogieman", "banshee", "phantom", "monster", "monsters", "demon",
            "demons", "devil", "devils", "exorcist", "possessed", "voodoo", "thriller", "horror",
            "fright", "nightmare", "nightmares", "undead", "poltergeist", "graveyard", "cemetery",
            "coffin", "tombstone", "pumpkin", "pumpkins",
        ],
        prefixes: ["spook", "witch", "zombie", "vampir", "vampyr", "werewol", "haunt", "ghost",
                   "skeleton", "frankenstein"],
        phrases: [
            "black magic", "monster mash", "trick or treat", "hocus pocus", "time warp",
            "dead mans party", "somebodys watching me", "bark at the moon", "bad moon rising",
            "psycho killer", "spell on you", "purple people eater", "full moon",
            "things that go bump", "living dead",
        ],
        albumUsesTitleCues: false,
        albumPhrases: ["halloween", "spooky", "spooktacular", "haunted house", "monster mash"],
        genres: ["halloween", "horror", "psychobilly"],
        veto: [],
        santaPlaces: [],
        searchTerms: [
            "halloween", "spooky", "ghost", "witch", "zombie", "vampire", "monster", "haunted",
            "werewolf", "skeleton", "devil", "thriller",
        ])
}
