import Foundation
import Testing
@testable import TVCore

@Suite struct DoubanRatingTests {
    @Test func readsTheIDWikidataGives() {
        let json = #"{"head":{"vars":["d"]},"results":{"bindings":[{"d":{"type":"literal","value":"1889243"}}]}}"#
        #expect(DoubanRating.parseID(Data(json.utf8)) == "1889243")
    }

    @Test func noRowMeansNoID() {
        let json = #"{"results":{"bindings":[]}}"#
        #expect(DoubanRating.parseID(Data(json.utf8)) == nil)
        #expect(DoubanRating.parseID(Data("not json".utf8)) == nil)
    }

    @Test func anIDThatIsNotDigitsIsRefused() {
        let json = #"{"results":{"bindings":[{"d":{"value":"12/../x"}}]}}"#
        #expect(DoubanRating.parseID(Data(json.utf8)) == nil)
    }

    @Test func readsTheScoreAndCount() {
        let json = #"{"title":"x","rating":{"count":2238783,"max":10,"star_count":4.5,"value":9.4}}"#
        #expect(DoubanRating.parseScore(Data(json.utf8)) == DoubanRating.Score(value: 9.4, count: 2238783))
    }

    @Test func fewRatingsAndNoScoreSayNothing() {
        #expect(DoubanRating.parseScore(Data(#"{"rating":{"count":3,"value":9.9}}"#.utf8)) == nil)
        #expect(DoubanRating.parseScore(Data(#"{"rating":{"count":0,"value":0}}"#.utf8)) == nil)
        #expect(DoubanRating.parseScore(Data(#"{"rating":null}"#.utf8)) == nil)
    }

    // Douban's suggest search lists a series season by season; the year picks the right one, and the
    // original title (sub_title) matches as well as the Chinese one.
    @Test func suggestPicksTheSeasonTheYearNames() {
        let json = #"[{"type":"movie","id":"35774681","title":"怪奇物语 第五季","sub_title":"Stranger Things","year":"2025"},{"type":"movie","id":"26359270","title":"怪奇物语 第一季","sub_title":"Stranger Things","year":"2016"}]"#
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "怪奇物语", year: 2016) == "26359270")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "Stranger Things", year: 2016) == "26359270")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "Stranger Things", year: nil) == "35774681")
    }

    @Test func suggestRefusesPeopleAndStrangers() {
        let json = #"[{"type":"celebrity","id":"100","title":"吴京","year":""},{"type":"movie","id":"26266848","title":"流浪地球","sub_title":"The Wandering Earth","year":"2019"}]"#
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "吴京", year: nil) == nil)
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "流浪地球", year: 2019) == "26266848")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "The Wandering Earth", year: 2019) == "26266848")
        #expect(DoubanRating.parseSuggest(Data(json.utf8), title: "完全无关的名字", year: 2019) == nil)
        #expect(DoubanRating.parseSuggest(Data("not json".utf8), title: "流浪地球", year: 2019) == nil)
    }
}
