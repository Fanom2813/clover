# Provider research

Compiled by `tools/build_providers.py` into `data/providers.json` (full record,
with each source's URL and verification date) and `src/catalog/providers.zon`
(what the app contains).

## Repositories used

| Repository | Last commit when read | Providers it contributed to |
|---|---|---:|
| [nejib1/Free-LLM](https://github.com/nejib1/Free-LLM) | 2026-11-30 | 84 |
| [mvalentsev/awesome-free-ai-coding](https://github.com/mvalentsev/awesome-free-ai-coding) | 2026-11-30 | 123 |
| [surendranb/free-inference](https://github.com/surendranb/free-inference) | 2026-11-30 | 48 |
| [pacocartones/free-llm-api-hub](https://github.com/pacocartones/free-llm-api-hub) | 2026-11-30 | 56 |
| [mnfst/awesome-free-llm-apis](https://github.com/mnfst/awesome-free-llm-apis) | 2026-11-30 | 16 |
| [for-the-zero/Free-LLM-Collection](https://github.com/for-the-zero/Free-LLM-Collection) | 2026-11-29 | 28 |
| [open-free-llm-api/awesome-freellm-apis](https://github.com/open-free-llm-api/awesome-freellm-apis) | 2026-11-30 | 23 |
| [mrlupien-ai/free-llm-apis](https://github.com/mrlupien-ai/free-llm-apis) | 2026-11-30 | 10 |

All five repositories named in `PROJECT.md` are among them. Also read: T3 Code
(UI), nanoui (UI toolkit) and vercel/geist-font. Search turned up further,
mostly smaller or regional lists that are not merged; they are candidates for a
later pass.

## Result

- 209 providers after deduplication, 759 models.
- The app shows the callable ones; the rest are in `data/providers.json` only.
- 138 remote providers are callable (an https OpenAI-compatible base URL), plus Ollama and LM Studio.
- 83 are listed by more than one source.
- Tiers: 101 free tier, 66 trial credits, 1 promotion, 9 local, 32 unclassified.

## Method

- Deduplicated by API host, then by normalised name.
- Tier by majority of sources; ties take the more cautious reading (trial over permanent).
- Limits are quoted from a source, never computed. Absent facts stay empty.
- URLs with placeholders, credentials or plain http (except loopback) are dropped.
- Dates are the **sources'** verification dates. Clover has not verified these
  entries with accounts. One live request was made, to OVHcloud's keyless
  endpoint (2026-12-01), which answered.
- Known limit: deduplication by name can leave regional or product variants as
  separate entries (for example Alibaba, Kilo).

## Authentication

| Method | Support |
|---|---|
| API key | every provider |
| Browser sign-in (OAuth PKCE) | OpenRouter ([docs](https://openrouter.ai/docs/guides/overview/auth/oauth)) |
| None | providers the sources mark keyless, and local servers |

Other vendors' consumer sign-ins (CLI or IDE logins) are not offered: they are
issued to those vendors' own clients, and reusing them would breach their terms.

## Refreshing

Clone the repositories above into one folder, then:

```sh
python3 -I tools/build_providers.py <folder>
```
