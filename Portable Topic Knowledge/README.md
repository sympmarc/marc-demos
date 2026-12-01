# Portable Topic Knowledge

A small Microsoft Copilot skill for saving useful knowledge from prior AI conversations in files you can take to another account or AI assistant.

**Created by Marc D. Anderson, Sympraxis Consulting.**

## What it does

Ask Copilot: **Export what we've discussed about [topic].**

Where supported by the available tools, the skill searches accessible conversations, preserves exact recovered excerpts, creates a concise topic knowledge document, indexes referenced links, and produces a ZIP and standalone Markdown document.

**It does not guarantee complete conversation history.** Search results may be excerpts or may come from previously saved archives. The skill should disclose what was and wasn't recovered.

## Install in Microsoft 365 Copilot

1. Download the release ZIP (`skill.zip`) without extracting it.
2. In Microsoft 365 Copilot, open the **Agents / Skills** management area. In interfaces that offer **More agents & plugins**, choose **Add > Upload**.
3. Upload `skill.zip`, review the skill details, and save. Menu names and availability can vary by account and tenant.
4. Start a new Copilot chat and ask: **Use Portable Topic Knowledge to export what we've discussed about [topic].**
5. Download the topic ZIP and standalone Markdown document. Check that the files contain the expected topic information.
6. Copy approved content to your destination account. Provide the standalone Markdown to the destination AI. Original account links may not work there.

No PowerShell or administrator permissions are required for the basic workflow. The user must have access to a Copilot environment that supports custom skills and file generation.

## Contents of the topic export

- `Portable_Knowledge.md`: concise summary of the actual topic.
- `Conversation_Evidence.md`: original text when accessible, with provenance.
- `Referenced_Files.md`: links and missing-file references.
- `README.md` and `manifest.json`: scope and limitations.

## Privacy

Review the generated archive before moving it outside its original account, particularly if it contains workplace or third-party information. This skill does not automatically transfer files between tenants.

## Contributing

Issues and pull requests are welcome. Keep the public skill tenant-neutral and do not commit personal conversation exports, credentials, client data, or private tenant identifiers. Describe the behavior you changed and how you tested it.

## Limitations

- Copilot may find conversation references without retrieving all messages.
- The skill cannot grant itself access to unavailable conversations or attachments.
- A valid ZIP is not proof of complete historical coverage.
- Some environments may not invoke custom skills automatically or generate files consistently.
