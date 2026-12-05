import Foundation

enum AppointmentClassifier {
    static func words(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func matches(title: String, location: String, team: [String]) -> Bool {
        let name = " " + words(title) + " "
        let place = " " + words(location) + " "
        func contains(_ terms: [String], in field: String) -> Bool {
            terms.contains { field.contains(" " + $0 + " ") }
        }
        if contains(["lecture","webinar","staff meeting","team meeting","inspection","pickup","pick up","interview","conference"], in: name) { return false }
        if contains(["physio","physiotherapy","physical therapy","occupational therapy","dental cleaning","dentist","eye exam","annual physical","checkup","check up","prenatal visit","telehealth visit","therapy session"], in: name) { return true }
        let visit = contains(["apt","appt","appointment","visit","follow up","followup","consult","consultation"], in: name)
        guard visit else { return false }
        let clinical = ["dr","doctor","md","clinic","medical","dental","cardiology","neurology","dermatology","oncology","hospital","pediatrician","optometrist","therapist","psychiatrist","specialist"]
        return contains(clinical, in: name) || contains(clinical, in: place) || team.contains {
            let person = words($0)
            return person.contains(" ") && contains([person], in: name + place)
        }
    }
}
