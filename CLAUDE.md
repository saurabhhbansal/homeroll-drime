# Rules for this repository

Read HANDOVER.md first (state, architecture, open items).

## The owner's data must survive every update (hard rule)

The owner uses the app daily; an update must never lose backup progress, previews, analysis or people.

- Never change the bundle IDs (`org.homeroll.drime`, `.share`, `.widget`) or the app group (`group.org.homeroll.drime`):
  the app container (ledger, previews, analysis) belongs to them.
- Persisted data lives in `Application Support/Drime/`: `library.sqlite` (Ledger: backup records, Drime listing,
  extras), `analysis.sqlite` (VisionStore), `faces.sqlite` (FaceStore), `video-copies/`, the OfflineStore previews,
  plus UserDefaults keys (`backup.*`, `optimize.*`, `freeup.*`, `analysis.*`). Never move, rename or wipe them
  on upgrade; `Ledger.reset()` only on an explicit Disconnect.
- Codable structs stored there (BackupRecord, CloudItem, ItemExtra, ItemSnapshot, ContentAnalysis, DetectedFace,
  FaceRecord, PersonRecord, AnalysisFile.*): **new fields must be Optional** (synthesized decoding ignores defaults
  of non-optional fields, and a row that fails to decode is silently skipped). Never rename or retype fields.
- SQLite: only `CREATE TABLE IF NOT EXISTS` / additive `ALTER TABLE … ADD COLUMN`; never drop tables or columns.
- Bump `VisionAnalyzer.version` only when re-analysis is really needed (it re-runs the whole library at night).
- Drime is the second safety net: reconcile matches by name+size, by SHA-256 (hash/check) and by stem+capture time,
  so a reinstall re-adopts everything without uploading again.

## Public repo

Live checks run against the owner's Drime account: print counts and yes/no only – never names, emails, file names,
hashes or tokens.
