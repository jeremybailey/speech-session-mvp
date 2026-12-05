// Run with the app's classifier source, using only synthetic event titles.
import Foundation

let cases: [(String, String, Bool)] = [
    ("dr apt.", "", true), ("DR. APPT.", "", true), ("Doctor appointment", "", true),
    ("Apt.", "", false), ("Apt. inspection", "", false), ("apt", "Example Medical Clinic", true),
    ("Follow-up", "", false), ("Follow-up with Taylor Example", "", true),
    ("Staff meeting", "Example Hospital", false), ("Dr lecture", "", false),
    ("Dentist", "", true), ("PRP", "", false), ("Pharmacy pick up", "", false),
    ("Dental cleaning", "", true), ("Adapt workshop", "Example Medical Clinic", false),
    ("Appointment", "Example Cafe", false), ("Cardiology consult", "", true),
    ("Follow up", "Taylor Example", true), ("Dental conference", "", false)
]
for (title, location, expected) in cases {
    let actual = AppointmentClassifier.matches(title:title, location:location, team:["Taylor Example"])
    precondition(actual == expected, "Incorrect classification for synthetic event: " + title)
}
print("Passed \(cases.count) synthetic appointment checks")
