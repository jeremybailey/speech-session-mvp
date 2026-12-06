# CollectiveCare Release Notes

Upload the signed pilot build to TestFlight so testers can install it. On the TestFlight build, open the launch update on a returning test account and the agreement on a fresh test account. Check both in Light and Dark appearance: each enabled primary button must have a white label on the brand-red fill, including the confirmation label while accepting. Record the results as `launchCTALightModePassed` and `launchCTADarkModePassed` in the release evidence. A previously dismissed update screen does not count as a check.

## TestFlight 1.0993 (309)

- **Visit reminders.** Open **Visit reminders** from the Account menu to review a year of upcoming appointments. Add reminders from your calendar or remove them from the list. Alerts use Time Sensitive delivery where iOS allows it.
- **Easier record capture.** Record, add photos, scan pages, or import files from one toolbar that stays above the keyboard. Expand transcripts and extracted text beneath each attachment.
- **More responsive chat.** Questions appear as soon as you tap Send. Use **Ask about my health story** from Home or **Ask about this record** from a saved record.
- **Recording fixes.** The app shows a retry message if the microphone is unavailable. Deleting the last audio attachment clears the timer.

## TestFlight 1.0993 (308)

- **Ask anything.** You can send a question while chat is loading, including just after adding a record. Your question is saved while it waits for an answer.

## TestFlight 1.0993 (307)

- **Redesigned practitioner summary.** We’re working directly with practitioners to make the summary more useful during visits. Preview your shareable PDF. Sensitive details are hidden by default, and you can choose to include them.
- **Appointment reminders.** Connect Apple Calendar in Settings → Appointment reminders. Preview the next 90 days and choose which visits to be reminded about. Tap a reminder to open a new record.
- **Apple Watch recording.** After updating on iPhone, open CollectiveCare in TestFlight and install the watch app under Information. Add Collective Care → Record to your watch face for one-tap recording.
- **Swipe left to delete.** Swipe left on a record in your health history and tap Delete. Confirm to remove the record and its original files, or cancel to keep it.

## TestFlight 1.0993 (258)

- Practitioner summaries group history by condition. Tap source links to open the original records.
- Practitioner PDFs let you exclude sensitive details before sharing. This option is on by default.
- This build requests faster processing for the largest draft and source audit when enabled on the pilot service. The existing source checks still run.

Please regenerate a practitioner summary, compare a few dates and treatment decisions with their original records, and try both settings of the sensitive-details toggle in the PDF preview.

## Local V1 trial — build 242

- Apply the accepted founder feedback behind the `founder-v1` practitioner-summary request flag; older clients retain their existing generation rules.
- Group clinical context, historical milestones and interventions by condition. Present history within Condition-Specific Summary, with When/Detail rows; omit Appointment Preparation.
- Keep relative periods as written. Use documented event/observation dates without converting record dates into historical event dates or assuming an elapsed appointment occurred.
- Include source-supported care-team identity, credentials and contacts; exclude unseen recommendations, licence numbers and relationship/biographical commentary.
- Show intervention status and response in the care-plan table, preserving uncertainty and reasons for discontinuation.
- Retain source links in the app and apply the approved sensitive-detail toggle to the organized PDF. Older prose/table summaries remain intact until regeneration.

Validation: Swift presentation, privacy and care-plan regression tests; TypeScript checks and summary/date workflow tests; iPhone build; synthetic provider workflow and rendered PDF review. Local testing only; no TestFlight distribution in this trial. V2 is unchanged. Clinical/source fidelity still requires review on the user's own regenerated example.

## Version 1.0993 (18)

- Refreshed pilot agreement presentation with release highlights, an app preview graphic, and clearer typography. Agreement wording and acceptance auditing are unchanged.
- Recover condition organization when an older cached result has expired.
- Allow an explicit retry of an expired overview result, while preventing automatic duplicate paid requests.

## Version 1.095

### Lock screen Live Activity while recording

Record and transcribe with controls visible on the lock screen and Dynamic Island.

- **Live Activity** appears while capturing or finishing transcription — plum branding with heart icon and live timer
- **Stop from lock screen** ends capture without unlocking the phone
- **Compact Dynamic Island** layout — heart + timer in the pill; expanded view stays tight
- Duplicate-save bug fixed when stopping from the Live Activity

### Background session recording

Recording continues when the app is backgrounded or the device sleeps (Granola-style continuous capture).

- **Background audio mode** keeps the mic pipeline alive during visits and journal entries
- **Interruption recovery** after calls, route changes, and media resets
- **File-first transcription** on Stop for Whisper backends; Apple Speech falls back to the saved CAF when live text is empty
- **Status in UI** — “Recording in background” and “Paused — call or system audio”

See `BACKGROUND_RECORDING.md` for a device test checklist.

### Traceable summary sources

Summary facts link back to the original entry they came from.

- **Source citation** on each summary card row — tap to open the original entry’s Source tab with excerpt highlight
- **Health summary** navigates to full entry detail (not just the file viewer) so context is preserved
- **Provenance** in the card editor is tappable when a source entry exists

---

## Version 1.093

### Source verification for summary entries

Practitioners can now open the original material behind any summarized fact.

- **Source tab** replaces Transcription on session detail — view PDFs, photos, scans, audio, and plain-text files
- **View source** on summary cards (session detail and health summary) jumps to the underlying file with optional excerpt context
- **Original files are kept** when importing PDFs, images, document scans, audio files, and live recordings
- **Share from Source** sends the actual file when available; legacy entries without saved files fall back to extracted text
- **Legacy sessions** show a clear banner and read-only transcript when the original upload was not retained

### Print-ready health summary PDFs

*(included in 1.092, still part of this build)*

- Share formatted PDF health summaries from session detail or the global health summary
- White, typography-based layout with heading hierarchy and bulleted entries
- Metadata indented under each bullet for clean clinical reading

### Summary cards

*(from recent releases, still active in this build)*

- Entries grouped by clinical status: Active → Resolved → Inactive
- Stacked sources for repeated facts across visits
- Liquid glass card styling with practitioner and date on each row

---

## Testing checklist (1.095)

- [ ] Start recording → lock phone 2+ min → unlock → Stop → full transcript and Source audio saved
- [ ] Live Activity shows on lock screen with timer; Stop saves exactly one entry
- [ ] Summary card source link opens original entry Source tab with excerpt
- [ ] Health summary source link opens entry detail on Source tab
- [ ] Background / interrupted status strings appear when applicable

## Testing checklist (1.093)

- [ ] Import a PDF and confirm Source tab shows the original document
- [ ] Take a photo or document scan and verify image pages appear in Source
- [ ] Record or import audio and confirm playback in Source
- [ ] Tap **View source** on a summary card — session detail switches to Source; health summary navigates to Source
- [ ] Share from Source tab — file is shared, not transcript text (for new imports)
- [ ] Open an older session — Source shows transcript fallback with “original not available” banner
- [ ] Share health summary as PDF and confirm typography layout
