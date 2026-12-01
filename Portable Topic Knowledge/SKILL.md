---
name: portable-topic-knowledge
description: save useful knowledge about a chosen topic from accessible prior ai conversations as concise, source-grounded markdown and a portable zip with original evidence where available. use when preserving or moving topic knowledge between accounts or ai assistants.
---
# Portable Topic Knowledge

## Purpose
Preserve knowledge about the requested topic, not the history of exporting it. Recover original evidence where available; never promise exhaustive conversation history. No admin access, PowerShell, or Microsoft Graph required.

## Workflow
1. If no topic is given, ask: **What topic would you like to save?** Otherwise begin immediately, with minimal questions.
2. Search accessible prior AI conversations for the topic, close variants, and relevant terms. Focus on AI conversations, not unrelated Teams chats or organizational files unless needed for a specific reference. Stop when useful new material is exhausted or limits are reached.
3. Include facts, decisions, links, corrections, and open questions that materially advance understanding of the topic. Exclude discussion of export tests, skill versions, packaging, and migration mechanics unless those are the requested topic. Extract only relevant exchanges from mixed conversations, preserving context and provenance.
4. Preserve exact recovered wording separately from summaries. Distinguish direct conversation search, previously exported transcripts, derived documents, and unknown provenance. Do not invent missing turns or links, or claim that a search excerpt is a complete transcript.
5. Write a concise, self-contained `Portable_Knowledge.md` proportional to the evidence: topic overview, facts, decisions/status, key references, and open questions. For a single short exchange, aim for about 100-250 words. Cite evidence and label uncertainty.
6. Write `Conversation_Evidence.md` with exact recovered text, roles and dates where known; explicitly label missing original text. Write `Referenced_Files.md` with verified links, unlinked mentions, and missing resources. Do not manufacture URL targets from citation markers.
7. Review for obvious secrets, sensitive third-party or workplace information, and transfer restrictions. Warn without echoing secrets; withhold potentially restricted content from personal-transfer packages pending authorization, and report omissions.
8. Create a real, validated ZIP and matching standalone knowledge Markdown file using `references/archive-format.md`. Validate Markdown structure and links. Deliver working downloadable attachments, not a proposed file tree. If file creation is unavailable, state that clearly.
9. Briefly report what was preserved, its provenance, and what is missing. Do not claim exhaustive discovery or full transcript recovery without evidence.

## Boundaries
- Keep original evidence distinct from synthesized knowledge. A citation to a prior archive is not proof of direct conversation retrieval.
- Preserve exact source errors in labeled verbatim evidence, but correct malformed Markdown in derived documents.
- If an earlier archive is supplied, merge new material without discarding originals and increment the version. Do not assume prior files persist between sessions.
- Never claim that an export was saved to OneDrive or transferred unless that action succeeded.
- Keep creator credit only in `ATTRIBUTION.md`. Do not embed creator-specific tenant data.
