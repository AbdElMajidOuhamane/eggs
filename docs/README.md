---
title: Writing Documentation
description: How the eggs docs follow Diátaxis and templates for new pages.
type: reference
---

# Writing Documentation

The `eggs` documentation is organized with the [Diátaxis framework](https://diataxis.fr/): pages are grouped by **user intent**, not by author convenience. Each page has one primary type, declared in its front matter.

## Page Types

| Directory | Type | User intent | What belongs there | What does not |
|---|---|---|---|---|
| `tutorials/` | Tutorial | "I want to learn." | A guided, step-by-step first success with visible results | Exhaustive options, edge cases, deep theory |
| `how-to/` | How-to guide | "I need to do something." | Numbered steps to accomplish a specific task | Conceptual background, full parameter tables |
| `reference/` | Reference | "I need specifics." | Exact signatures, fields, flags, status codes, limits | Tutorials, opinions, long explanations |
| `explanation/` | Explanation | "I want to understand why." | Design reasoning, lifecycle mechanics, tradeoffs, context | Step-by-step instructions |

Tutorials are for beginners; how-tos assume a competent user. Reference and explanation serve readers at any experience level.

## Front Matter

Every content page starts with YAML front matter (`docs/index.md` is the navigation landing page and uses `type: index`):

```yaml
---
title: Page Title
description: One sentence describing what the reader gets from this page.
type: tutorial | how-to | reference | explanation
audience: beginners        # optional; useful for tutorials/how-tos
---
```

## Templates

### Tutorial

```markdown
# Title

What the reader will build and why it matters.

**Prerequisites:** ...

## 1. First step

...commands/code...

**Success check:** what the reader should see.

## Next steps

- Link to a how-to, reference, or explanation page.
```

### How-to guide

```markdown
# Title

What task this guide completes.

**Prerequisites:** ...

## 1. Step

...commands/code...

**Success check:** ...

## Caveats / Common pitfalls

- Move long background to an explanation page and link to it.

## Related

- Links to reference, explanation, and related how-tos.
```

### Reference

```markdown
# Title

Scope statement: what this reference covers.

## Tables of exact fields, flags, routes, status codes

| Field | Meaning |
|---|---|
| ... | ... |

## Related

- Links to task guides and explanations.
```

### Explanation

```markdown
# Title

The question or concept this page explains and why it matters.

## Sections describing design, reasoning, and tradeoffs

...

## Related

- Links to tutorials, how-tos, and reference pages.
```

## Rules of Thumb

- **One type per page.** If a page mixes "how" and "why", split it and cross-link.
- **Link across types.** Tutorials point to how-tos and reference; how-tos point to reference and explanation; reference points back to task guides.
- **Move theory out of how-tos.** Keep steps crisp and link to explanation.
- **Keep reference factual and complete.** Put advice and narrative elsewhere.
- **Avoid page sprawl.** Split a tutorial that grows too long into smaller pages with one goal each.
- **Update links when moving pages.** Check `README.md`, `docs/index.md`, and `ARCHITECTURE.md`.
