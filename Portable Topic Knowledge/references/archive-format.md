# Minimal archive contract

Deliver `<Topic>_Knowledge_Export_v<N>.zip` and `<Topic>_Portable_Knowledge_v<N>.md` using filesystem-safe topic names and matching versions. First export defaults to v1.

ZIP root must contain:
- `README.md`: topic, export date, plain-language coverage, short import steps.
- `Portable_Knowledge.md`: concise, self-contained knowledge only about the requested topic.
- `Conversation_Evidence.md`: recovered exact wording with roles/dates when known, provenance and missing-content labels.
- `Referenced_Files.md`: verified URLs, unlinked mentions, missing originals.
- `manifest.json`: topic, UTC export time, source type/IDs when known, status per source, exclusions, file inventory.

Before delivery:
1. Verify ZIP opens and contains required files. Verify standalone Markdown matches ZIP copy.
2. Ensure any claimed original text actually appears in Conversation_Evidence.md, not merely a summary.
3. Remove unrelated export-testing narrative from the topic knowledge document.
4. Validate Markdown headings, emphasis, escaped characters and links; do not silently alter original quoted wording.
5. Preserve verified original URLs; mark missing link targets instead of inventing them.
6. Distinguish direct history retrieval from earlier archives or derived sources.
7. Flag potentially sensitive content before packaging; do not reproduce secrets in warnings.
8. Return real downloadable files. Distinguish generated download from saved or transferred files.

For import, copy the ZIP and standalone Markdown to approved destination storage. Give the standalone Markdown to the destination AI and ask it to cite what it knows and identify gaps. Do not assume ZIP internals are automatically indexed.
